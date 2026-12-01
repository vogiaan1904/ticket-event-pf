# k3s on a single stoppable EC2

The everyday environment. One `t3.large` in a public subnet runs *the entire stack* — all 10 app workloads plus Postgres, Redis, Redpanda and Temporal as Kubernetes workloads. The only things outside the box are the things AWS runs better and cheaper than a pod: **DynamoDB**, **ECR**, and **S3** (Terraform state).

**Why one box and not ECS/EKS/Lightsail:** three constraints have to hold at once — a real Kubernetes API, ≤$20/mo, and a single switch that stops all of it. Only k3s-on-one-EC2 satisfies all three: one `stop-instances` halts every datastore and every service together, because they share a machine, and the data survives on EBS. EKS is rejected as the *daily* environment on its ~$73/mo control-plane floor alone, not on merit.

---

## The two Terraform root modules

State lives in an S3 backend (`backend "s3" {}`, config passed at `init`). `envs/k3s` reads `envs/foundation` through `terraform_remote_state` — so the box can be destroyed and rebuilt without touching the account-wide resources.

### `envs/foundation` — account-wide, long-lived

| Module | What it creates | Notes |
|---|---|---|
| `budget` | One monthly COST budget + Cost Anomaly Detection | **Applied before any compute.** Limit is the *panic ceiling* ($40); notifications at 50% ($20, the real target), 100% actual, and 100% forecast. One budget keeps it inside the free tier. |
| `vpc` | `10.0.0.0/16`, IGW, **2 public subnets** (`10.0.1.0/24`, `10.0.2.0/24`) in the first two AZs, one public route table, free S3 and DynamoDB gateway endpoints | **No NAT gateway** — saves ~$32/mo. The endpoints: `cost-and-guardrails.md` § NAT gateways. Subnets are tagged `kubernetes.io/role/elb=1` so a future EKS ALB controller can discover them. |
| `ecr` | 13 repositories under `ticketbottle/*` | `scan_on_push`, MUTABLE tags (a per-branch moving tag *and* `:sha-…`), lifecycle: expire untagged after 3 days, keep last 30 tagged. |
| `dynamodb` | Table `ticketbottle-orders` | `PAY_PER_REQUEST`, `PK`/`SK`, plus `GSI1` and `GSI2` (both projection `ALL`). Single-table design for `order-svc`. |
| `iam_ci` | GitHub OIDC provider + role `ticketbottle-github-actions-ecr` | Thumbprint fetched dynamically via the `tls` provider so it survives GitHub cert rotations. Trust policy: `repo:<owner>/<repo>:*` (any branch), `aud=sts.amazonaws.com`. |

### `envs/k3s` — the disposable box

Just `module.ec2_k3s`, fed the VPC id, the **first** public subnet, and the DynamoDB table ARN from foundation's outputs.

---

## The `ec2-k3s` module, piece by piece

| Resource | Detail | Why it's like that |
|---|---|---|
| AMI | Amazon Linux 2023, x86_64, resolved from the **SSM public parameter** | Never a hard-coded AMI id — those are region-specific and go stale. |
| `aws_instance` | `t3.large`, **50GB gp3** root volume (`root_volume_gb`), `associate_public_ip_address = true` | **Ephemeral** auto-assigned IP, deliberately *not* an Elastic IP — an EIP bills 24/7 even while the instance is stopped (see cost reference). The IP therefore **changes on every start**. |
| `metadata_options` | `http_tokens = "required"` (IMDSv2), `hop_limit = 2` | IMDSv2 blocks the classic SSRF→credential-theft path. Hop limit 2 lets a *pod* (one extra network hop) still reach IMDS. |
| Security group | **No ingress**; all egress | Nothing on the internet can open a socket to this box. SSH arrives through SSM Session Manager, which the agent dials out to; IAM decides who connects. Why: `docs/decisions/0038`. |
| IAM role `ticketbottle-k3s-node` | DynamoDB CRUD+Query+Scan scoped to *that table and its indexes*; `ecr:GetAuthorizationToken` on `*` (the API requires it); ECR pull scoped to `repository/ticketbottle/*` | Least privilege with the one unavoidable wildcard called out. Plus the managed `AmazonSSMManagedInstanceCore`, so the SSM agent registers. |
| Key pair | `ticketbottle-k3s`, from a local public key path | |

### user-data — what happens on first boot

`modules/ec2-k3s/user-data.sh.tftpl`:

1. Installs **k3s** (single node, bundled Traefik) with `--write-kubeconfig-mode 644` so the kubeconfig can be `scp`'d out, waits for the node to be `Ready`, creates namespace `ticketbottle`.
2. Writes `/usr/local/bin/refresh-ecr-secret.sh`, which mints an ECR token from the **instance profile**, writes it as a `docker-registry` secret named `regcred`, and patches the namespace's `default` ServiceAccount with `imagePullSecrets: [regcred]`.
3. Installs a systemd **timer** (`OnBootSec=90`, `OnUnitActiveSec=6h`) to re-run it, then runs it once immediately.

**Why the refresher exists:** ECR authorization tokens expire after 12 hours. A pull secret created once by hand silently rots and every pod goes `ImagePullBackOff` the next day. The timer converts a long-lived-secret problem into a short-lived-token loop backed by the instance's own identity.

---

## The credential chain — the single most important gotcha

The AWS SDK resolves credentials in a **fixed order, first match wins**:

```
1. Env vars  AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY   ← checked FIRST
2. Shared config  ~/.aws/credentials
3. Container / EKS (IRSA)  AWS_WEB_IDENTITY_TOKEN_FILE
4. EC2 instance profile  IMDS 169.254.169.254            ← what the box WANTS
```

Any `AWS_ACCESS_KEY_ID` in the pod's environment stops the SDK at **step 1**; DynamoDB auth then fails and the instance profile at step 4 never gets a look. An empty string is *not* safe either — an empty env var is still *set*, and the chain still stops at step 1.

**So the chart renders no static key at all.** `templates/apps/config.yaml` has no `AWS_ACCESS_KEY_ID`, and there is no value to add one. With no env creds and no `~/.aws`, resolution falls through to the instance profile.

`services/order-svc/pkg/dynamodb/client.go` cooperates: it only injects static creds when `DYNAMODB_ENDPOINT != ""`. Empty endpoint → plain `LoadDefaultConfig` → the chain above.

> 90% of "why can't my app reach AWS from EC2?" is a stale env var or `~/.aws` file shadowing the instance profile.

---

## What runs on the box

Namespace `ticketbottle`, from `deploy/helm/ticketbottle`.

**App tier — 10 Deployments** (all from `_appservice.tpl`, one replica each, config from a per-service ConfigMap, TCP readiness probes on the gRPC ports):

| Workload | Port | Service object |
|---|---|---|
| `app-gateway` | 3000 HTTP | **NodePort 30000** — the only exposed one |
| `user-service` | 50052 gRPC | ClusterIP |
| `event-service` | 50053 gRPC | ClusterIP |
| `order-service` | 50054 gRPC | ClusterIP · saga orchestrator |
| `order-consumer` | — | none (Kafka consumer) |
| `payment-service` | 50055 gRPC | ClusterIP |
| `waitroom-service` | 50056 gRPC | ClusterIP |
| `inventory-service` | 50057 gRPC | ClusterIP |
| `outbox-relay` | — | none (LISTEN/NOTIFY relay → Kafka) |
| `payment-webhook` | — | ClusterIP (simulated provider webhook adapter) |

Every workload with a Service sleeps in `preStop` before SIGTERM, and `app-gateway` alone gets a
longer grace period to drain its keep-alive clients. Both come from `shutdown` in `values.yaml`;
why and how long: `docs/decisions/0015-app-pods-sleep-before-sigterm.md`,
`docs/decisions/0016-the-gateway-drains-for-up-to-65s.md`.

Plus migration **Jobs** (`user-migrate`, `event-migrate`, `payment-migrate`): Helm hooks that run Prisma migrations before an upgrade rolls the services, and after a first install, when Postgres is new. Why: `docs/decisions/0022-a-migration-runs-before-the-code-that-needs-it.md`.

**Infra tier — trimmed to fit one box:**

| Component | Kind | Trim vs. the original stack |
|---|---|---|
| PostgreSQL | StatefulSet + PVC (5Gi) | **1 instance, 4 databases** (user/event/payment/inventory) instead of 4 containers |
| Redis | StatefulSet + PVC (1Gi) | 1 instance, logical DBs, instead of 2 |
| Redpanda | StatefulSet + PVC (5Gi) | Kafka-API compatible, **drops Zookeeper** (~1GB vs ~3GB). Sarama/KafkaJS clients unchanged. |
| Temporal | Deployment | **No Elasticsearch** — SQL/Postgres visibility. ES alone wants 1–2GB. |
| DynamoDB | *(absent)* | the real AWS table; the chart has no DynamoDB pod |

PVCs are backed by k3s's `local-path` provisioner writing to the **gp3 root volume**. That's what makes the stop/start data guarantee work: stopping an EC2 instance preserves its EBS volumes.

---

## `values-k3s.yaml` — what the box overrides

```yaml
target: k3s
image: { tag: dev, pullPolicy: Always }      # registry and tag set at deploy by `make k3s-deploy`
paymentEvents: { enabled: true }             # in-cluster payment path, same as EKS
outboxRelay:   { enabled: true }
postgres: { storage: 5Gi }                   # PVCs sized for the real box
redpanda: { storage: 5Gi }
redis:    { storage: 1Gi }
monitoring: { enabled: true, targets: ... }  # every workload scraped on :2112
temporal: { ui: { enabled: true } }
```

Real DynamoDB is the chart's default — `order.dynamodbEndpoint` is empty in
`values.yaml` — so no overlay mentions it.

The **registry is deliberately not in git** (it contains the account id); `make k3s-deploy` passes it, and the tag, at deploy time:

```bash
helm upgrade --install tb deploy/helm/ticketbottle -n ticketbottle --create-namespace \
  -f deploy/helm/ticketbottle/values-k3s.yaml -f deploy/secrets.values.yaml \
  --set image.registry="${ACCOUNT}.dkr.ecr.us-east-1.amazonaws.com/" \
  --set image.tag="sha-${COMMIT}" --wait --timeout 10m
```

**Deploy the sha, not the branch tag.** `:dev` moves, but a helm upgrade that sets `:dev` again leaves the pod spec unchanged, so nothing rolls and the old pods keep serving the old build — `pullPolicy: Always` only acts when a pod is created. `make k3s-deploy` therefore resolves `:dev` (or `REF=<branch>`) to the immutable `sha-<commit>` tag CI pushed beside it and deploys that; it refuses if the tag names no single build. To confirm what runs, compare a pod's `imageID` digest with ECR.

---

## Image pipeline — GitHub Actions → ECR

`.github/workflows/build-push-ecr.yml`, on push to `main` touching `services/**` or `deploy/adapters/**` (plus `workflow_dispatch`).

- `permissions: id-token: write` → `configure-aws-credentials@v4` with `role-to-assume: ${{ vars.AWS_CI_ROLE_ARN }}` — **OIDC, no stored keys**.
- A 13-entry matrix: 10 runtime images + 3 Prisma `migrate` images (built from the `builder` **target** of the same Dockerfile).
- Buildx, `cache-from/to: type=gha` scoped per repo, tagged `:sha-<commit>` **and** a moving tag named for the branch — `main` → `:latest`, anything else → its own name. Builds on push to `main` and `dev`; other branches build only via `workflow_dispatch`, and cannot repoint another branch's tag.

Nothing is ever built on a developer machine or on the box. CI is the only builder, which is what keeps both of them thin.

---

## Operating it — the k3s section of `deploy/Makefile`

```bash
make -C deploy start-ec2-k3s     # start + wait until the SSM agent is Online
make -C deploy tunnel-ec2-k3s    # blocks; its own terminal (needs session-manager-plugin)
make -C deploy k3s-kubeconfig    # scp /etc/rancher/k3s/k3s.yaml -> /tmp/k3s.yaml
export KUBECONFIG=/tmp/k3s.yaml
make -C deploy k3s-gate2         # purchase flow against GW=http://localhost:3000/api
make -C deploy stop-ec2-k3s      # THE COST SWITCH — compute billing halts, EBS survives
make -C deploy k3s-ip            # current public IP
```

**Access is SSH-tunnel-only, over SSM.** `ssh` targets the instance id through `ProxyCommand aws ssm start-session` (`SSH_OPTS` in the Makefile), so the IP neither changes the command nor needs allowlisting. `localhost:3000` on the workstation forwards to the box's NodePort 30000 (the gateway). There is no ALB, no public HTTP, no ingress hostname. The `gate1-purchase-flow.sh` script was parameterised with `GW=` precisely so the same acceptance test drives k3s (through the tunnel) and EKS (through the ALB) unchanged.

The host key is deliberately **not persisted** (`UserKnownHostsFile=/dev/null` in `SSH_OPTS`): a replaced box comes back with a new key, and SSM has already tied the session to the instance id through IAM.

---

## Gate 2 — the acceptance criteria

1. **Gate 2a:** the full purchase flow (Waitroom → Order/Temporal → Inventory → Payment → Kafka → confirm → slot freed) green against the k3s box, pulling images from ECR, writing orders to real DynamoDB.
2. **Gate 2b:** `stop-instances` → `start-instances` → the flow still green **and prior data still present** — proving the PVC-on-EBS story.

## Known rough edges

- **The SSM agent registers about 1–2 minutes after boot.** `start-ec2-k3s` waits for it; a tunnel opened sooner fails `TargetNotConnected`.
- **Single node, single replica, no HA.** Intentional here; horizontal scaling and node-failure recovery are properties of the EKS target.
- **Secrets are plain K8s Secrets/ConfigMaps.** External Secrets Operator with AWS Secrets Manager is the documented next step.
- **`payment-webhook` is a simulated provider**, not a real PSP callback. A Lambda + API Gateway payment path is optional future work.
