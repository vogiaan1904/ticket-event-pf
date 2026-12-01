# Cost model & guardrails

Cost is a **first-class design constraint** here, not an afterthought. The hard ceiling is **$20/mo of real spend**, and the projected steady state is ~$17–19/mo — but only because the guardrails below hold. Every one of them exists because the alternative was measured, not guessed.

---

## The budget module runs before any compute

`deploy/terraform/modules/budget/` is applied **first**, before the VPC, before the instance. That ordering is the point: the alarm must exist before there is anything that can spend.

- **One monthly COST budget**, limit = the **panic ceiling** ($40, `var.monthly_budget_usd`). One budget keeps it in the AWS Budgets free tier (first two are free).
- Three notifications to `var.alert_email`: **50% actual** ($20 — the real target), **100% actual** ($40), and **100% forecast** (we're *going* to blow it).
- **Cost Anomaly Detection**: a DIMENSIONAL monitor on SERVICE, daily subscription, alerting on anomalies ≥ $5.

**Set the budget on actual/unblended cost, not the credit-inclusive view.** This is the subtle one: with credits applied, the "your bill" number can read ~$0 while resources quietly accrue real charges against the credit balance. A budget watching the credit-inclusive figure would stay silent until the day the credits run dry — and then the bill arrives all at once. Watching unblended spend means the alarm fires on the day a resource is forgotten, not months later.

---

## Where the money actually goes (k3s on EC2, us-east-1)

| Line item | Est. monthly | Notes |
|---|---|---|
| EC2 `t3.large` on-demand, toggled off when idle | ~$2.75–12.50 | **scales with running hours** |
| EBS gp3 50GB | ~$4 | **billed even while the instance is stopped** — the dominant persistent cost |
| Public IPv4 (ephemeral, while running) | ~$0.75 | see the trap below |
| DynamoDB on-demand | ~$0.50 | on-demand pricing at this request volume |
| ECR storage (~3GB) | ~$0.30 | lifecycle policy keeps it lean |
| Data transfer out | ~$0 | first 100GB/mo free |
| **k3s box total** | **~$8** | |
| EKS sessions (control plane + spot nodes + ALB, destroyed after) | ~$9–11 | per set of sessions, not standing cost |
| CI (GitHub Actions free tier) | $0 | |

**Always-on `t3.large` on-demand ≈ $66/mo.** The toggle-off switch is *the* thing that makes this affordable — it is not an optimisation, it's load-bearing.

**Swing factors:** EBS size and EKS session count. Everything else is noise.

---

## The four traps

**1 — Elastic IPs bill while stopped.** Since Feb 2024 AWS charges ~$0.005/hr (~$3.60/mo) per public IPv4 — including an EIP **that is attached to a stopped instance**. A parked EIP would silently negate the entire saving from stopping the box. **Design rule: use the ephemeral auto-assigned public IP** (bills only while running, ~$0.75/mo). The cost is that the IP changes on every start — accepted deliberately, and why `make start-ec2-k3s` re-prints the SSH command and the host key isn't pinned.

**2 — NAT gateways.** $0.045/hr + $0.045/GB in us-east-1 — **~$32/mo standing**, which is why the k3s box sits in a public subnet behind a security group admitting port 22 from one IP, and why no NAT exists in `envs/foundation`.

> **The $32/mo figure is a *standing* cost, and it does not transfer to an ephemeral target.** NAT bills hourly, so a two-hour EKS session pays ~$0.09 plus processing — about **$0.22** all in. `envs/eks` therefore has a `private_nodes` toggle that creates one, **in the EKS env** so `terraform destroy` takes the meter with it. Judge a NAT by how long it stands up, not by its monthly rate. Private *subnets* are free either way: no `0.0.0.0/0` route, no bill.

Two free **gateway endpoints** are attached to both route tables. **S3:** ECR keeps image layers in S3, so the bulk of a pull bypasses the NAT's per-GB charge entirely. **DynamoDB:** order writes skip the NAT, so checkout does not depend on a single-AZ NAT; its policy admits only the orders table ([0046](../../../../docs/decisions/0046-dynamodb-is-reached-through-a-table-scoped-gateway-endpoint.md)). On the public route table neither saves money (S3 and DynamoDB over the IGW are free in-region); it keeps the path the same whichever subnets the nodes sit in.

**3 — Orphaned load balancers (EKS).** An ALB created by the Load Balancer Controller in response to a k8s `Ingress` is *not* in Terraform state and *survives* `terraform destroy`. Delete the k8s objects first; `eks-teardown.sh` does this in order, and `eks-leak-check.sh` proves it.

**4 — EBS volumes from PVCs.** Dynamically provisioned volumes with a `Retain` policy outlive the cluster. `helm uninstall` before destroying, then check for unattached volumes in the console.

---

## Session shutdown checklist

1. `make -C deploy stop-ec2-k3s` (or `terraform destroy` for the EKS env).
2. Confirm in the console that nothing billable is left: no running instance, no orphan LB / EIP / NAT / unattached volume.
3. **Never** leave either environment up overnight. **Never** run k3s-EC2 and EKS at the same time.
4. Weekly: glance at AWS Budgets (unblended) and Cost Explorer.

---

## Deliberate cost decisions worth knowing

These come up whenever someone asks "why not just…":

| Decision | Saves | Costs |
|---|---|---|
| No NAT gateway; public subnet + tight SG (k3s, and EKS by default) | ~$32/mo standing | egress goes out the instance's public IP; SG is the only barrier. On EKS, `private_nodes = true` buys AWS's recommended layout back for ~$0.22/session |
| Ephemeral IP over Elastic IP | ~$2.85/mo | IP changes every start — fresh tunnel each session |
| Redpanda instead of Kafka + Zookeeper | ~2GB RAM (→ smaller instance) | not the JVM Kafka most deployments run; wire-compatible, so client code is unchanged |
| Temporal with SQL visibility, no Elasticsearch | ~1–2GB RAM | no advanced workflow search |
| 1 Postgres with 4 databases, 1 Redis | 4 containers | a single failure domain for all four services' data |
| `us-east-1` rather than the nearest region | ~15–20% vs `ap-southeast-1` | latency, which this access pattern (kubectl and SSH) is insensitive to |
| Real DynamoDB instead of a simulator | — | ~$0.50/mo, and it exercises real IAM semantics that a simulator does not |
| `t3.large` on-demand as default | predictability | 8GB is tight; the documented fallback is **`t3.xlarge` on spot — more RAM for less money** (~$11.5/mo) |

**Why spot is acceptable on a single stateful box here** (it normally isn't): all persistent data is already on EBS (survives interruption) or in DynamoDB (off-box), and the box is already treated as ephemeral-when-off. A spot interruption is functionally a `make stop` nobody triggered. The only real downside is an occasional "capacity unavailable" on start, which an interruption-tolerant workload can absorb.

**Graviton (`t4g`) is a deferred ~20% lever, not a gate.** It requires arm64 rebuilds of every app *and* infra image, and prior multi-architecture work showed that friction is non-trivial. Documented as a future optimisation.
