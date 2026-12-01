# Ephemeral EKS

The managed-Kubernetes target. `ticketbottle-eks` runs Kubernetes 1.36 with two non-burstable nodes across
the two foundation subnets, the EBS CSI addon and three RDS Postgres instances, and is created for a session and destroyed after
it. It is **never** run simultaneously with the k3s box — `eks-guard` enforces that.

EKS is deliberately not the everyday environment: its ~$73/mo control-plane floor would consume the
entire budget, and the k3s box answers the same questions for ~$8/mo. What EKS answers that k3s
cannot is below.

**The order table is the IRSA proof.** An order written on EKS survives the cluster's destruction,
because DynamoDB lives in `envs/foundation`, off-cluster. The node role carries no DynamoDB
permission at all, so nothing but the `order-service` ServiceAccount could have written that row.

> ⚠️ **There is no stop switch.** The control plane bills $0.10/hr from `apply` to `destroy` whether
> or not a pod is running. The scripted off switch is `make -C deploy eks-down`, which runs the
> ordered teardown and then the leak check — end every session with it; nothing else stops the billing.
>
> Check whether it's up before assuming anything: `aws eks list-clusters --region us-east-1`. An
> empty list is the only proof.

---

## What changes relative to the k3s box

The chart is the same. The app topology is the same. Five things change:

| Concern | k3s box | EKS | Why it matters |
|---|---|---|---|
| **Control plane** | k3s process on the instance you own | AWS-managed, multi-AZ, you never see the masters | managed vs self-hosted trade-off |
| **Nodes** | the same one instance | managed node group on **spot** (`m6a.large`/`m6i.large`, non-burstable: [0039](../../../../docs/decisions/0039-eks-gets-rds-before-its-door-is-measured.md)), placed by `private_nodes` (§ node placement); `node_capacity_type=ON_DEMAND` for a door sweep, which a reclaim would end ([0043](../../../../docs/decisions/0043-the-door-sweep-runs-on-on-demand-nodes.md)) | node lifecycle, spot interruption, drain |
| **Postgres** | StatefulSet on the node's disk | **three RDS Multi-AZ instances** (`payment`, `inventory`, `shared`), each password from Secrets Manager through the CSI driver; clients speak TLS, unverified ([0042](../../../../docs/decisions/0042-eks-postgres-clients-speak-tls-unverified.md)) | a failure domain per split: `docs/design/eks-stateful-tier.md` |
| **Ingress** | NodePort 30000 + SSH tunnel | **ALB** via the AWS Load Balancer Controller, real public hostname | `Ingress` → cloud LB, target groups, health checks |
| **AWS credentials** | EC2 **instance profile** (node-wide) | **IRSA** — per-ServiceAccount IAM role via OIDC | per-workload least privilege |

The last row is the real prize, and it was built as a *provable* claim rather than a config step:
the node role is deliberately granted **no DynamoDB permission at all** (`modules/eks/main.tf`, the
three managed policies are worker-node / CNI / ECR-read-only). On the k3s box every pod
inherits DynamoDB from IMDS. Here, exactly one ServiceAccount can reach the orders table — so a
green Gate 3a *is* the proof that IRSA authenticated, not a coincidence.

Three IRSA roles exist: `ebs-csi` (inside `modules/eks`), `alb-controller` and `order-service` (both
in `envs/eks/main.tf`). Only `order-service` gets DynamoDB, scoped to the table ARN and its indexes.
Five more, one per Postgres client (`user-service`, `event-service`, `temporal`,
`payment-service`, `inventory-service`), each read only its own host's password secret:
on 2026-11-24 `payment-service`'s was refused inventory's with `AccessDeniedException`.

---

## The split that trips people up: Terraform vs cluster-side

`terraform apply` does **not** give you a deployable cluster. Two pieces live in the cluster, not in
state, and must be re-run after **every** apply:

1. the **`gp3` StorageClass** (`deploy/k8s/eks/storageclass-gp3.yaml`) — EKS's only default class is
   a legacy `gp2` pointing at the removed in-tree provisioner;
2. the **AWS Load Balancer Controller** (Helm, wearing its IRSA role).

Both are `deploy/scripts/eks-bootstrap.sh` (idempotent). Then `deploy/scripts/eks-deploy.sh`
generates the account-specific values (ECR registry, order IRSA role ARN, ALB subnets, the `/32` you deploy from)
from `terraform output` so they never enter git, installs the chart, and blocks until the ALB serves.

Order for a session: `terraform apply` → `eks-bootstrap.sh` → `eks-deploy.sh` → gate → teardown.

---

## What the k3s foundation already pre-wired for this

Two decisions in the shared infrastructure exist *only* to make EKS a delta rather than a rewrite:

1. **Two public subnets across two AZs** (`10.0.1.0/24` in AZ-a, `10.0.2.0/24` in AZ-b), even though
   the k3s box only occupies the first. EKS requires subnets in ≥2 AZs; an ALB needs ≥2 to place its
   ENIs. Both spot nodes duly landed one per AZ.
2. **`kubernetes.io/role/elb = "1"` on both subnets** — the tag the AWS Load Balancer Controller uses
   to *discover* where it may place public load balancers. Without it the controller fails with a
   confusing "no subnets found".

Also reused as-is: ECR (both targets pull the same images), the DynamoDB table, the budget module,
the S3 state bucket, and the entire Helm chart. `envs/eks` **reads** `envs/foundation` via
`terraform_remote_state` — it never recreates the VPC.

---

## The chart delta — a few switches, zero forked templates

Invariant #1 held, and it is worth checking that it stays held:

```bash
helm template tb deploy/helm/ticketbottle -f deploy/helm/ticketbottle/values-k3s.yaml > /tmp/k3s.yaml
helm template tb deploy/helm/ticketbottle -f deploy/helm/ticketbottle/values-eks.yaml > /tmp/eks.yaml
diff /tmp/k3s.yaml /tmp/eks.yaml     # every hunk is one of the switches below
```

- `storageClass: gp3` — empty on k3s, so the key is omitted entirely and it keeps its default provisioner.
- `gateway.nodePort: null` — `null` (not omitted, not `0`) removes the key from merged values, the
  `{{- if .nodePort }}` guard goes false, and the Service falls back to `ClusterIP` behind the ALB.
- `ingress.enabled: true` + ALB annotations — `target-type: ip` (pod IPs direct via the VPC CNI),
  `healthcheck-path: /api` (the gateway serves under `APP_GLOBAL_PREFIX=api`; `/` would 404 every
  target into unhealthy), and `inbound-cidrs` locked to your `/32` because the stack ships dev secrets.
- `serviceAccount.order.*` — creates the SA and stamps the `eks.amazonaws.com/role-arn` annotation.
- `postgres.enabled: false`, `postgres.tls: true` — the StatefulSet is gone; each client builds its
  DSN from its host's Secret, with TLS in its own dialect.
- `waitroom.releaseRate: 4` — EKS's door, measured 2026-11-24 (`docs/design/admission-sizing.md`).

The DynamoDB config is **identical to k3s** — both take the chart default, an empty
`order.dynamodbEndpoint`. The difference is *where the credentials come from*, not any app config:
with no env creds the SDK chain reaches the web-identity step instead of IMDS. This is why
`config.yaml` renders **no** AWS key env vars — an empty-string one would still win over IMDS.

The network path is the DynamoDB gateway endpoint, not the NAT: it changes routing, not DNS,
so `order.dynamodbEndpoint` stays empty. Its policy repeats the IRSA role's table and actions;
a new action needs both, or it fails as `AccessDenied` only from inside the VPC
([0046](../../../../docs/decisions/0046-dynamodb-is-reached-through-a-table-scoped-gateway-endpoint.md)).

---

## Node placement — `private_nodes`

`envs/eks/variables.tf` carries a boolean that picks between the two layouts AWS
documents. Both are real; they differ in price and in what they prove.

| `private_nodes` | Nodes | Egress | Session cost | What it is |
|---|---|---|---|---|
| `false` | public subnets | straight out the IGW | $0.73 | AWS's "using only public subnets" layout |
| `true` (default, 0039) | private subnets | NAT gateway created in `envs/eks` | ~$0.95 | AWS's **recommended** layout |

**Why `false` is defensible and not sloppy.** AWS documents public-subnet nodes as
one of three valid configurations, with one condition: *"While not recommended, if
you choose to deploy your worker nodes in public subnets, implement AWS security
group rules to limit their exposure."* The cluster SG admits nothing from
`0.0.0.0/0`; the API endpoint is open but admits only IAM-authenticated callers (0041). The condition is met.

**Why `true` exists anyway.** The reason to avoid a NAT gateway is its **$32/mo**
standing cost — a monthly argument. This cluster is ephemeral, and NAT bills
**hourly** ($0.045/hr + $0.045/GB in us-east-1), so a two-hour session pays about
**$0.22**. The rule that rejects NAT on the k3s box does not transfer to a target
that cannot idle. Every showcase EKS repo worth comparing against advertises
private nodes; at $0.22 there is no reason to be the exception.

The NAT lives in `envs/eks`, never in `envs/foundation` — it is created and
destroyed with the cluster, so the meter cannot outlive the session. `private_nodes
= false` produces a plan identical to the public-only layout, cluster subnets
included, so the toggle costs nothing when it is off.

**Private subnets themselves are free** and live in `envs/foundation`
(`10.0.11.0/24`, `10.0.12.0/24`). A subnet with no `0.0.0.0/0` route bills nothing,
which is also why the stateful-tier design puts RDS there.

### IMDS is pinned, and that strengthens the IRSA claim

`modules/eks` attaches a launch template for one reason: a managed node group has
no other way to set metadata options. It sets IMDSv2 `required` and
**`http_put_response_hop_limit = 1`**, which stops a *pod* from reaching
`169.254.169.254` while the kubelet on the host still can.

That turns the headline property from a policy statement into a network fact: the
node role has no DynamoDB permission **and a pod cannot reach the node role at
all.** Safe because every workload needing AWS credentials has an IRSA role.
Note the k3s box deliberately uses hop limit **2** — there, pods *must* reach the
instance profile, because IRSA does not exist on that target.

> Attaching a launch template moves `disk_size` off the node group; it is now
> `block_device_mappings` in the template (gp3, encrypted). Setting both is an error.

---

## Deliberate deviations — do not "restore" an earlier design

Two things diverge from the original design and are correct as shipped. Don't "restore" the
earlier shape:

| Earlier design | Shipped | Why |
|---|---|---|
| `irsa-role` `policy_arns` is a `list(string)` used with `toset()` | a **map keyed by a static label** (`{ alb_controller = ... }`) | `for_each` keys must be known at plan time; an ARN that comes from a resource isn't |
| redpanda StatefulSet unchanged | gained an **`fsGroup`** | CSI-provisioned EBS volumes mount root-owned; redpanda runs non-root |

---

## Gate 3 — and why the destroy half is the hard half

1. Full purchase flow green on EKS (**Gate 3a**), via `deploy/scripts/gate1-purchase-flow.sh` with
   `GW=http://<alb-hostname>/api`.
2. `terraform destroy` leaves **no leaked billable resources** (**Gate 3b**).

Half of Gate 3 is a *cleanup* test, deliberately. The classic EKS bill-after-destroy comes from
resources Terraform never created and therefore never deletes:

- **ALBs and their security groups** created by the Load Balancer Controller in response to an
  `Ingress`. Delete the k8s `Ingress` **before** `terraform destroy`, or the ALB is orphaned and
  bills forever. This is the single most likely leak here.
- **EBS volumes** from dynamically provisioned PVCs. The `gp3` class uses `reclaimPolicy: Delete`
  specifically so `helm uninstall` takes the volumes with it — verify, don't assume.
- **NAT gateways / EIPs** if a private-subnet layout is ever introduced. The VPC has none; keep it so.
- **CloudWatch log groups** — which is why `enabled_cluster_log_types` is deliberately left unset.

**The teardown is scripted, and the order is the entire content of the script**
(`deploy/scripts/eks-teardown.sh`):

| Step | What | Why it must be here |
|---|---|---|
| 1 | `kubectl delete ingress --all`, then **poll until the ALB is gone** | The controller must still be alive to receive the delete and reconcile the ALB away. Deletion is async; destroying the cluster mid-delete orphans the ALB with nobody left who knows it should die. |
| 2 | `helm uninstall tb` | Deployments, Services, StatefulSets, ConfigMaps. |
| 3 | `kubectl delete pvc --all`, then poll for PVs → 0 | **`helm uninstall` does not delete `volumeClaimTemplate` PVCs.** Kubernetes orphans them deliberately so a re-created StatefulSet can re-adopt its data. With `reclaimPolicy: Delete`, deleting the PVC is what deletes the EBS volume. |
| 4 | `helm uninstall aws-load-balancer-controller` | Removes its admission webhook cleanly; a dangling one makes later `kubectl` calls hang. |
| 5 | `terraform destroy` | Now, and only now, everything remaining *is* in state. |

`eks-leak-check.sh` then asserts ten things and exits nonzero on any leak — clusters, node-group
instances, load balancers, target groups, cluster-tagged EBS volumes, **any** unattached volume
account-wide, Elastic IPs, NAT gateways, `k8s-*` security groups, and CloudWatch log groups. It reads
the VPC id from the **foundation** state, because `envs/eks` state is empty after a destroy.

**`eks-sweep-orphans.sh` exists because this failed once.** If credentials expire mid-session,
`kubectl` looks "down", the cluster gets destroyed with the LB controller still owning an ALB, and
the ALB, its target groups, its `k8s-*` security groups and the PVC-backed volumes are stranded with
nothing left to clean them up. The sweeper deletes exactly those — narrowly scoped to `k8s-*`-named
ELB resources and `available` volumes tagged as Kubernetes PVCs — and retries, because target groups
and security groups cannot be deleted until the ELB's listeners and ENIs finish releasing
asynchronously.

---

## What the cluster is for beyond a green deploy

A green Gate 3 proves the chart runs on managed Kubernetes. What remains is proving it **behaves**,
which is what the cluster exists to make possible:

- **Node-loss recovery** — terminate a node mid-purchase; the Temporal saga resumes and the outbox
  redelivers. This is the first test a simpler architecture would fail, and so the best available
  evidence that the complexity bought something.
- **HPA + load test** the virtual queue and inventory under real concurrency. Two ceilings are known
  in advance and neither is fixed by adding replicas — see § scaling limits below.
- **Rollouts behind the ALB** — the `preStop` sleep was measured on k3s only, through kube-proxy;
  the ALB deregisters targets on its own, slower clock. Measure through the ALB before EKS carries
  traffic (`docs/decisions/0015-app-pods-sleep-before-sigterm.md`, *Consequences*).
- **Observability** — metrics first (metrics-server is not installed by EKS); distributed tracing is
  a later, larger piece because it means instrumenting seven services in two languages.
- Optional: ACM + Route 53 TLS on the ALB, PITR/backups.
  **Karpenter is not worth it here** — a node autoscaler earns its keep at tens of nodes; on two it
  adds a controller and an IAM role in exchange for nothing observable.

---

## Scaling limits already known from reading the code

Two ceilings exist today. Neither is a bug, and neither is lifted by scaling:

**1 — the connection ceiling.** `templates/infra/postgres.yaml` runs the stock `postgres` image with
no `max_connections` override, i.e. the default **100**. `services/inventory-svc/config/config.go`
defaults `POSTGRES_MAX_OPEN_CONNS` to **25 per replica**. Four `inventory-service` replicas exhaust
the server on their own, and the failure lands on `user-service` / `event-service` /
`payment-service` as `FATAL: sorry, too many clients already` — services that were never under load.
That is k3s. On EKS inventory has its own `db.t4g.small`, 181 connections, sized for its pool
([0040](../../../../docs/decisions/0040-inventory-rds-is-sized-for-its-pool.md)).

**2 — the lock ceiling.** `services/inventory-svc/internal/services/reservation.go` reserves with a
guarded conditional `UPDATE` per class in ascending id order — `WHERE … AND reserved + sold + q <=
total` — and takes **no** `SELECT … FOR UPDATE` (removed in `35e864f`). This is *correct*: under
READ COMMITTED, Postgres re-checks the predicate against the newest committed row after taking its
own lock, so overselling is structurally impossible. The row is still held from that `UPDATE` to
`COMMIT`, so one hot ticket class is processed serially — throughput is bounded by lock hold time,
not replica count. Measured ~1300 reserves/sec, peaking at four concurrent reservers:
`docs/plans/2026-09-22-inventory-contention-benchmark.md`.

**Consequence: do not autoscale `inventory-service`.** Replicas cost 25 connections each and buy no
throughput on the contended path.

**Ceiling 2 is not reached at the shipped configuration**, so it is not a to-do. The waitroom admits
at most its door speed — 4 a second on EKS, 2 on k3s, both measured — against a ~1300/sec
ceiling. Lifting it is a data-model change worth making
only if the admission rate is raised toward it.

**3 — every PVC-backed pod is pinned to one availability zone.** The EBS CSI driver writes node
affinity onto each PersistentVolume, because an EBS volume physically exists in one AZ.
`redis` and `redpanda` (and on k3s `postgres`) are single-replica StatefulSets, so a node loss relocates them
only if a replacement node appears **in the same zone**; otherwise they sit `Pending` with
`volume node affinity conflict`. `WaitForFirstConsumer` solves initial placement, not relocation.
A node-group replacement shows it: on 2026-11-23 every pending pod took the first node Ready until
it held 29, the VPC CNI's limit on an `m6a.large`, and Redpanda's zone was that node's, so Redpanda
stayed `Pending` until pods were moved off by hand. Prefix delegation lifts the 29; it is phase (f)'s
first task, not built before it ([0045](../../../../docs/decisions/0045-node-loss-capacity-waits-for-the-gate-that-tests-it.md)).

---

## A property of the end state worth stating plainly

On EKS the **stateful tier does not survive a teardown.** `reclaimPolicy: Delete` is what makes
Gate 3b passable, and RDS skips its final snapshot, so Postgres / Redis / Redpanda / Temporal data is destroyed with every
`terraform destroy` and re-seeded next session. The k3s box's "stop/start preserves data" property has no
EKS equivalent.

Across the whole estate only three things are durable: the **DynamoDB table**, the **ECR images**,
and the **S3 tfstate**. That is by design — it is what makes the toggle-off discipline safe rather
than nerve-racking — but it is also why the k3s box remains the everyday environment rather than a
stepping stone to be discarded.

---

## If asked to compare k3s vs EKS

Be honest about the trade, don't sell EKS:

| | k3s on one EC2 | EKS |
|---|---|---|
| Cost floor | ~$8/mo, ~$0 when stopped | ~$73/mo control plane alone, $0 only when destroyed |
| Off switch | `stop-instances`, 30s, data survives | `terraform destroy`, minutes, must rebuild state |
| HA | none — one node | multi-AZ control plane, replaceable nodes |
| Ingress | NodePort + SSH tunnel | real ALB with a public hostname |
| Credentials | node-wide instance profile | per-ServiceAccount IRSA |
| K8s API | identical (k3s is CNCF-conformant) | identical |
| Best for | cost-constrained daily development | proving managed-Kubernetes and cloud-native ops |

The API surface being *identical* is what makes the targets interchangeable: Deployments,
StatefulSets, PVCs, Services and Helm behave the same on the $8/mo box as on EKS.
