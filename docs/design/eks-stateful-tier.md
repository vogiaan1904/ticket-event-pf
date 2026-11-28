# EKS stateful tier — design

**Status:** phases (a) and (a2) built and proven; **phases (b)–(f) deferred
2026-09-19**, and kept deferred on 2026-10-12 until a door is planned above about 20
a second ([0031](../decisions/0031-the-next-work-is-ranked-by-what-a-buyer-can-hit.md)).
**(b)–(d) resumed 2026-11-20** ([0039](../decisions/0039-eks-gets-rds-before-its-door-is-measured.md)),
with `shared` at `db.t4g.small`, and **proven on EKS 2026-11-24**, where the door was
then measured at 4 a second; (e)–(f) stay deferred. Work order:
`docs/plans/2026-11-20-eks-rds-then-the-door.md`.
Phase (a)'s work order: `docs/plans/2026-09-19-eks-stateful-tier-phase-a.md`.
**Target:** the `values-eks.yaml` deploy target only. k3s is unchanged.

## The problem

One `postgres` StatefulSet holds six databases: `ticketbottle_user`, `_event`,
`_payment`, `_inventory`, plus Temporal's `temporal` and `temporal_visibility`.
Four services and the workflow engine therefore share one process, one
connection limit, one disk and one failure domain.

That is the coupling the saga exists to avoid. The platform pays the full price
of distributed data — Temporal orchestration, compensation, a transactional
outbox, eventual consistency — and gets none of the isolation that price is
supposed to buy. Losing that single pod takes down every service at once, which
is the one failure a saga cannot compensate for.

Two existing artifacts already record the problem:

- `gate4b-chaos.sh` refuses to terminate a node hosting any PVC-backed pod. A
  chaos test that must route around part of the system is saying that part has
  no recovery story.
- Redpanda runs at `replicas: 1`, so the log has replication factor 1. The
  outbox guarantees payment → Kafka and marks the row published, but a single
  broker's disk loss drops events the outbox now believes were delivered. The
  pattern is correct; the deployment undercuts its guarantee.

Neither is caused by the budget. Both would still be wrong on managed services.

## Goal

EKS becomes an **ephemeral production-shape rehearsal**: created for a session,
running the real topology while up, destroyed after. The deliverable is not "we
use RDS now" — it is that Gate 4b can terminate *any* node and the purchase flow
survives, because nothing irreplaceable is left in the cluster.

## Decisions

| Decision | Call | Why |
|---|---|---|
| EKS lifecycle | Ephemeral, unchanged | No stop switch; sessions stay short |
| Postgres | **3 RDS Multi-AZ instances** | Splits the failure domain; cost below |
| Instance split | `payment` \| `inventory` \| `shared` | Each split has a stateable reason (below) |
| Kafka | **Redpanda in-cluster, RF=3** | MSK costs 25–40 min of session time to create and destroy |
| Redis | **Unchanged, single replica** | Holds waitroom queue state; losing it makes buyers re-queue, not lose money |
| Credentials | **Secrets Manager + Secrets Store CSI, per-service IRSA** | Keeps invariant #2: identity, not a stored secret |
| Subnet placement | **New private subnets, no NAT** | Private subnets are free; only NAT bills, and RDS needs no egress |
| Chart mechanism | **Values-gated `postgres.enabled`** | Mirrors the existing `dynamodb.enabled` precedent |

### Why these three instances

- **payment** — the money path. A shared outage here costs real money, and the
  outbox rows that record what was charged live in it.
- **inventory** — the contended one. It owns the oversell guard and the
  100-connection ceiling (`POSTGRES_MAX_OPEN_CONNS: 25` × 4 replicas). Its own
  instance makes that budget a per-instance number rather than a shared one.
- **shared** — `user`, `event`, and Temporal's two databases. Low traffic, and a
  shared outage there is recoverable.

> **"Low traffic" describes today's load, not the design.** Temporal writes
> workflow history, polls task queues and updates visibility once per in-flight
> order, so its database load scales with **concurrent checkouts**, not with
> traffic generally. Concurrent checkouts are bounded by each event's tickets
> and by about door speed × the 6m30s checkout lifetime: about 1600 at EKS's measured door of
> 4 a second ([admission-sizing](admission-sizing.md), [0025](../decisions/0025-an-event-admits-buyers-only-while-it-has-tickets-for-them.md),
> [0027](../decisions/0027-an-admitted-buyer-has-five-minutes-to-start-a-checkout.md)).
> Into the thousands, Temporal becomes the platform's heaviest writer — at which point this grouping, and
> `shared`'s `db.t4g.small` at 2 burstable vCPU and 2 GiB, both invert. The split below is
> sized for failure isolation; re-size it against measured load before any
> on-sale admitting more than low hundreds concurrently.
>
> Measured on k3s 2026-09-27, `shared` is not idle even at ten to forty
> concurrent checkouts: Temporal is Postgres's heaviest writer by far.
> `docs/plans/2026-09-27-checkout-latency-decomposition.md#what-this-says`.

Five instances (one per service) was considered and rejected: the two extra
instances buy isolation between `user` and `event`, which have no meaningful
contention and no independent failure story worth $0.14/hr.

## Chart changes

Approach A, following `dynamodb.enabled`. A second mechanism for the same idea
would be exactly the drift invariant #1 warns about.

**`values.yaml`**

```yaml
postgres:
  enabled: true          # false on EKS; the StatefulSet stops rendering
  hosts:                 # all three resolve to the in-cluster Service by default
    payment: postgres
    inventory: postgres
    shared: postgres
```

**`templates/infra/postgres.yaml`** — wrapped in `{{- if .Values.postgres.enabled }}`.

**`templates/apps/config.yaml`** — stops hardcoding host `postgres`; each DSN
reads `.Values.postgres.hosts.<role>`. `DATABASE_PASSWORD` and the password
inside `DATABASE_URL` leave the ConfigMap entirely.

> No ConfigMap holds the password, on any target (phase (a);
> `tests/assert-render.sh`). On k3s it lives in each service's Secret; on EKS the
> CSI driver syncs it from Secrets Manager.

**`values-k3s.yaml`** — unchanged. All three hosts default to `postgres`, so it
renders byte-identical to today. This is the acceptance
test for the chart phase.

**`values-eks.yaml`** — `postgres.enabled: false`; the three hosts and password
ARNs come from Terraform outputs, passed by `deploy/scripts/eks-deploy.sh`.

## Terraform changes

**`modules/vpc`** — **BUILT 2026-09-18.** Gained `private_subnet_cidrs`
(`10.0.11.0/24`, `10.0.12.0/24`), a private route table with **no NAT route**, and
a free S3 gateway endpoint on both route tables. Additive: existing public subnets
and their IDs do not change. It lives in `envs/foundation`, so the k3s target sees the new subnets but
is not otherwise affected.

**`modules/rds`** — **BUILT 2026-11-21.** One `aws_db_instance`, instantiated three
times from `envs/eks`:

- `engine = postgres` 15, `multi_az = true`; `shared` and `inventory` on
  `db.t4g.small`, `payment` on `db.t4g.micro` ([0039](../decisions/0039-eks-gets-rds-before-its-door-is-measured.md),
  [0040](../decisions/0040-inventory-rds-is-sized-for-its-pool.md))
- `publicly_accessible = false`, in the private DB subnet group
- security group allowing 5432 **from the cluster security group only**, which the
  managed nodes carry
- `skip_final_snapshot = true`, `backup_retention_period = 1` — ephemeral
- a 40-character alphanumeric `random_password`, written to a Secrets Manager secret
  with `recovery_window_in_days = 0`, so destroy deletes it and the next session can
  reuse its name. Alphanumeric because the chart places it inside a DSN, and Prisma
  reads only a URL; an RDS-managed password can hold `#`, `?` or `%`, which a URL
  would need encoded. It is in the (encrypted) S3 state.

**`envs/eks`** — the `aws_db_subnet_group` over the private subnets (here, not in
`envs/foundation`, so it lives and dies with the cluster) and `module "rds"` over the
three instances (**BUILT 2026-11-21**); for phase (c), the
`aws-secrets-store-csi-driver-provider` EKS add-on with `syncSecret` on, and one IRSA
role per ServiceAccount (`user-service`, `event-service`, `temporal`,
`payment-service`, `inventory-service`), each allowed only its host's secret
(**BUILT 2026-11-23; run on EKS 2026-11-23**).

## Credentials

Terraform generates a password per instance and stores it in Secrets Manager.
The Secrets Store CSI driver with the AWS provider mounts it into the pod; the
pod is authorised by IRSA. The chart has one `SecretProviderClass` per host
(`pg-payment`, `pg-inventory`, `pg-shared`), selected by `postgres.passwordArns`
(`templates/_postgres.tpl`):

- The driver syncs the mounted password into Secret `pg-<host>`, because the apps
  read env, not files. Each DSN is composed in the pod spec as
  `postgresql://root:$(DATABASE_PASSWORD)@…`, from the same helper k3s's Secrets use.
- k3s renders byte-identical: `passwordArns` is empty there.
- The synced Secret is readable in-cluster by anything with `get secrets` in the
  namespace, as k3s's are. IAM separates what each pod can *fetch*, not what the
  namespace can read.

**Each service's IRSA role is scoped to its own secret ARN.** `payment-service`
cannot read `inventory`'s credential. The failure-domain split is therefore
enforced at the IAM layer as well as the network layer, which is the part worth
demonstrating — it is the difference between separation and the appearance of it.

## Migrations

Each migration Job's `wait-postgres` initContainer waits on its own service's host,
from config (phase (a); `tests/assert-render.sh`).

RDS creates exactly one database per instance, so the `shared` instance needs
`ticketbottle_user`, `ticketbottle_event`, `temporal` and `temporal_visibility`
created explicitly. Temporal's `auto-setup` creates its own two when
`SKIP_DB_CREATE=false` and it has a superuser. Every other pod that reads a DSN,
the migration Jobs included, runs an `ensure-db` init container that creates its
own database if it is missing (**BUILT 2026-11-23; run on EKS 2026-11-23**). Per pod,
not a hook, because a Helm `--wait` install waits for the apps before any
post-install hook, and inventory's `AutoMigrate` needs its database at boot.

Every client speaks TLS to RDS, which refuses one that does not: `rds.force_ssl` is
`1` in `default.postgres15` (read 2026-11-23). `postgres.tls` turns it on per target,
encrypted but not verified; each client's setting and the reason it is not verified
are in [0042](../decisions/0042-eks-postgres-clients-speak-tls-unverified.md).

## Redpanda RF=3

Larger than a replica-count change. The StatefulSet runs
`--mode=dev-container --smp=1`, which is explicitly a single-node mode. RF=3
means leaving dev-container mode: real seed servers, per-broker identity, an
anti-affinity rule spreading brokers across three AZs, and topic creation with
`--replicas 3`.

Kept in scope because RF=1 silently weakens a guarantee the outbox design
claims, but sequenced late — the RDS work is independently valuable and this is
the piece most likely to need iteration.

## Gate 4b

The victim guard drops its refusal of Postgres PVCs. Redis remains PVC-backed
and single-replica, so the guard keeps refusing nodes that host *it* — an
honest, narrower exclusion than today's blanket rule, and one whose reason can
be stated in a sentence.

**First, one node must hold the stack.** The VPC CNI gives an `m6a.large` at most 29
pods, and the stack runs about 37, so a lost node strands pods whatever the guard
allows. Phase (f) starts with VPC CNI prefix delegation, about 110 pods a node, and
checks that a surviving node holds every pod ([0045](../decisions/0045-node-loss-capacity-waits-for-the-gate-that-tests-it.md)).

## Phasing

Each phase leaves the tree deployable. (a) is worth landing on its own even if
the rest slips.

| # | Phase | Done when |
|---|---|---|
| a | Chart toggles + values | **DONE 2026-09-20** — overlays render byte-identical, every DSN served from a Secret, purchase-flow gate green on k3s revision 27 |
| a2 | Private subnets + `private_nodes` toggle | **DONE 2026-09-19** — Gate 3a green with `private_nodes = true`, nodes on `10.0.11.44` / `10.0.12.233` |
| b | `modules/rds` ×3 in the private subnets **— DONE 2026-11-21** (endpoints reachable from a pod; inventory resized, 0040) | `terraform apply` in `envs/eks`; three endpoints reachable from a node |
| c | Secrets Manager + CSI + per-service IRSA **— DONE 2026-11-24** (`payment-service`'s role refused inventory's secret) | On EKS, no password in any ConfigMap or values file; on k3s, none in a ConfigMap |
| d | Migrations against three endpoints **— DONE 2026-11-23** (six databases; Gate 3 green after clients spoke TLS, [0042](../decisions/0042-eks-postgres-clients-speak-tls-unverified.md)) | All six databases exist and migrate; purchase flow completes on EKS |
| e | Redpanda RF=3 **— DEFERRED** | Topics report `--replicas 3`; a broker delete loses no event |
| f | Prefix delegation, then the Gate 4b guard **— DEFERRED** ([0045](../decisions/0045-node-loss-capacity-waits-for-the-gate-that-tests-it.md)) | One node holds every pod; any node terminable except the Redis host; flow survives |

## Relationship to the scope pivot

This spec was written on 2026-09-16, hours after a decision to stop growing the
infra side of the project. Reconciled 2026-09-19:

- **(a2) stands.** A half-migrated node placement is worse than either end state,
  and Gate 3a is green against it.
- **(a) stands, for its credential fix.** The Postgres password is in a ConfigMap
  on *every* target, where `kubectl describe` prints it in full.
  That is a defect independent of whether RDS is ever built. **Task 5 — the
  `values-eks.yaml` placeholder hosts — is out of scope**: unresolvable hostnames
  for instances nobody is building are not worth committing.
- **(b)–(f) were deferred** behind a ranked backlog: lift the inventory
  serialization ceiling *and measure it*, test the four NestJS services, and more
  order-flow-shaped correctness work.

**That ranking no longer holds (2026-09-23).** Both items that outranked this
work are resolved:

- The four NestJS services are under CI.
- The inventory ceiling was measured, and it is **not reachable**. Reserve
  sustains ~1300/sec; the waitroom admits at most its door speed, 10 a
  second at EKS's unmeasured default and 2 on k3s. Method and numbers:
  `docs/plans/2026-09-22-inventory-contention-benchmark.md`.

So (b)–(f) are no longer deferred *for the stated reason*. Whether they are the
next work is an open call rather than a settled one.

Deferred is not cancelled. The problem statement above is still true: one
StatefulSet holding six databases is the coupling the saga exists to avoid.

## Success criteria

- [x] `helm template -f values-k3s.yaml` renders byte-identical to the current
      output. `tests/assert-render.sh`, against the k3s golden.
- [ ] `make -C deploy k3s-gate2` passes with no RDS in the picture. No run recorded
      since `d488675`; `k3s-load` ran 371 sagas on 2026-11-28.
- [x] On EKS, the purchase flow completes with three RDS instances behind it.
      Gate 3, 2026-11-23.
- [ ] `payment`'s RDS instance reboots with `inventory` unaffected and the queue
      still admitting. Planned, not run: `docs/plans/2026-11-28-payment-rds-failover.md`.
- [ ] Gate 4b terminates a node hosting `order-service` **and** a former
      Postgres PVC-carrying workload, and the flow survives. Phase (f).
- [x] No pod holds a database password sourced from a ConfigMap, and on EKS none
      from a values file either (CSI, 2026-11-23). k3s's reaches its Secret from the
      gitignored `secrets.values.yaml`.
- [x] `terraform destroy` leaves nothing billing: `eks-leak-check.sh` reports every
      line OK, including the three RDS instances and their subnet group. Gate 3b,
      2026-11-24.

## Non-goals

- **MSK.** Priced and rejected: 25–40 minutes of session time to create and
  destroy, against a Redpanda RF=3 that gets the same architectural property.
- **ElastiCache.** Redis holds recoverable queue state.
- **Always-on EKS.** The cluster stays ephemeral.
- **Per-service instances for `user` and `event`.** See "Why these three".
- **A standing NAT gateway.** Node placement is now a toggle rather than a
  non-goal: `envs/eks` takes `private_nodes`, and when it is true the NAT is
  created *in that env* so `terraform destroy` removes the meter. Default stays
  `false` (public nodes, SG-only exposure, the layout AWS documents with that
  condition attached); `true` buys AWS's recommended layout for ~$0.22/session.
  `envs/foundation` never creates one.

## Cost

About $0.48 a cluster-hour on spot nodes: $0.45 with `shared` on `db.t4g.small`
([0039](../decisions/0039-eks-gets-rds-before-its-door-is-measured.md)), plus $0.03
for inventory's ([0040](../decisions/0040-inventory-rds-is-sized-for-its-pool.md)).
On-demand nodes add about $0.09 ([0043](../decisions/0043-the-door-sweep-runs-on-on-demand-nodes.md)).
Private subnets add nothing; no NAT gateway is created.

## Risks

- **RDS provisioning is 15–20 minutes** and Multi-AZ deletion is not instant.
  Session turnaround grows. Mitigation: provision the three in parallel, and
  keep `skip_final_snapshot = true`.
- **The VPC module is shared with k3s.** The change is additive, but it is
  applied in `envs/foundation`, so a mistake there affects a running box. Apply
  and inspect the plan with the box stopped.
- **Redpanda RF=3 on 2 spot nodes** cannot satisfy a 3-AZ anti-affinity rule.
  Either the node group grows to 3 during this work, or the rule is
  `preferredDuringScheduling` with the limitation recorded.
