# Payment's database fails over under load

**Status:** planned 2026-11-28; not run.

**Question it serves:** the stateful tier's success criterion that `payment`'s RDS
instance can go down with `inventory` unaffected and the queue still admitting
([design](../design/eks-stateful-tier.md#success-criteria)). Phases (b)–(d) proved the
stack runs on three instances; nothing yet shows that losing one leaves the others
working, which is the split's only reason to exist ([*The problem*](../design/eks-stateful-tier.md#the-problem)).

**Method:** a forced Multi-AZ failover (`aws rds reboot-db-instance
--force-failover`), not a plain reboot. A failover moves the endpoint's DNS to the
standby, so it also tests whether clients drop their dead connections and reconnect;
a reboot keeps the same host and tests only waiting.

## Context

Checked in the code, 2026-11-28:
- The instance is `ticketbottle-eks-payment`, Multi-AZ (`modules/rds/main.tf:41`;
  `envs/eks/main.tf:151` names it `${cluster_name}-payment`).
- Three workloads read it: `payment-service` (Prisma), `payment-webhook`, and
  `outbox-relay` (`pg`, one dedicated `LISTEN outbox_new` connection that reconnects
  with 1–30s backoff on `error`/`end`, plus a 5s safety poll; `outbox-relay/src/runtime.ts:35-82`).
- `CreatePaymentIntent` runs as a regular activity under `getCreateOrderActivityOptions`:
  5 attempts, 1s backoff doubling, so a fast-failing call is given up about 15s in
  (`order-svc/internal/workflows/options.go:23`, `steps.go:99`). A failover of 1–2
  minutes outlasts it: checkouts that reach the payment step then fail and compensate.
- payment-service maps any exception that is not an `RpcException` to `INTERNAL`
  (`payment-svc/src/common/filters/global-grpc-exception.filter.ts:19-25`), and
  order-svc's `mapWorkflowError` passes an unrecognised failure through
  (`order-svc/internal/order/service/order.go:53`). A lost database is a dependency
  being down, `UNAVAILABLE` by the taxonomy; today it is likely to reach the buyer as
  500 and page. The run settles what it actually is.
- `purchase.js` fires the webhook once and counts a 4xx/5xx as `unexpected`
  (`deploy/loadtest/purchase.js:149-150`). A real provider retries; this load does not,
  so an order whose webhook failed ends by timing out at its hold's expiry, 6m30s
  ([0024](../decisions/0024-an-unpaid-order-times-out-when-its-hold-expires.md),
  [0036](../decisions/0036-a-hold-outlives-the-payment-window-by-30s.md)).
- `gate4b-chaos.sh` is the shape to follow: load that outlasts the fault, a refusal to
  inject until buyers are mid-purchase, and assertions read from Postgres through `pg.sh`.

## Tasks

### 1. `deploy/scripts/gate-rds-failover.sh`

On EKS, with `GW` set:
1. Start load at the door of 4 a second for long enough that a baseline minute, the
   failover and a two-minute recovery window all land inside it: `DURATION` 7m,
   `TOTAL` 5000 so inventory cannot sell out.
2. Wait until the sold counter shows purchases in flight, as `gate4b-chaos.sh` does;
   refuse to inject otherwise.
3. Record the time, then `aws rds reboot-db-instance --db-instance-identifier
   ticketbottle-eks-payment --force-failover`; poll `describe-db-instances` until
   `available` and record the time again. That is the outage window.
4. After the load ends, wait 6m30s for every unpaid hold to expire, then assert:

| Check | Pass |
|---|---|
| Waitroom admits through the window | every 15s of the window has a new reservation (a reserve follows each admission and precedes the payment step) |
| inventory unaffected | no inventory reply, on any method, other than `OK`/`FAILED_PRECONDITION` in the window |
| No hold stranded | no reservation `ACTIVE` past its `expires_at` once the expiry worker has ticked; the class's `reserved` equals the sum of its `ACTIVE` rows' `qty` |
| No payment lost | every `COMPLETED` payment row has a `CONFIRMED` reservation (orders are in DynamoDB; ConfirmOrder confirms inventory first); the outbox has no row past its retry cap ([0017](../decisions/0017-an-exhausted-payment-event-pages.md)) |
| Recovery | confirms in the second minute after `available` are at least 0.8 of the minute before the failover |

**Check first:** each assertion goes red under a mutation (an expired `ACTIVE` row
inserted by hand, a completed payment with no order) before the run counts.

### 2. The run, on EKS

One run on on-demand nodes ([0043](../decisions/0043-the-door-sweep-runs-on-on-demand-nodes.md)),
after Temporal is idle. Record, for the outage window:
- `tb_grpc_requests_total` by `service` and `code` for `payment-service`,
  `order-service` and `api-gateway`: which code the outage produced, and whether any
  of it was `INTERNAL`.
- `outbox-relay` logs: whether the `LISTEN` connection saw `error`/`end` and
  reconnected, or sat silent on the old primary until the safety poll carried it.
- `tb_outbox_publish_lag_seconds` across the window.
- `payment-webhook`'s status codes for the webhooks that landed inside it.
- `deploy/scripts/rds-load.sh payment` and `inventory` over the run, so inventory's
  instance is shown untouched.

Run it in the same session as the next EKS load, which also records Temporal's
working set for the open OOM question.

### 3. Close

Results go under *Results* below; tick the design's criterion if every check passes.
If the outage reaches the buyer or the pager as `INTERNAL`, that is a taxonomy
defect: draft the decision on its mapping before fixing it.

## Results

Not run.
