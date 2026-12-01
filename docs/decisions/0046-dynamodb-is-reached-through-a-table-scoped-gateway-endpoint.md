# 0046 — DynamoDB is reached through a gateway endpoint scoped to the orders table

**Date:** 2026-12-01
**Status:** accepted
**Arc:** vpc-endpoints — no plan; settled in session, from a question about how order-service reaches DynamoDB on EKS
**Where it lives:** `deploy/terraform/modules/vpc/main.tf` (`aws_vpc_endpoint.dynamodb`, `dynamodb_endpoint`), `deploy/terraform/envs/foundation/main.tf` (`dynamodb_table_arns`)

| Question | Chose | Instead of | Cost |
|---|---|---|---|
| How does traffic from inside the VPC reach DynamoDB, and what may it reach there? | A gateway endpoint on both route tables, whose policy admits only the orders table, its indexes and order-service's ten actions | The public regional endpoint, through the NAT gateway on private nodes and the IGW on public ones | A new table or action needs the IRSA role and the endpoint policy changed together; one missed is `AccessDenied` from inside the VPC while the same call works from a laptop |

## Context

order-service writes orders to `ticketbottle-orders` in `envs/foundation`. Its
credentials come from IRSA on EKS and the instance profile on k3s; the network path
was never chosen. With an empty `order.dynamodbEndpoint` the SDK resolves the public
regional name, so on private nodes every order write crossed the NAT gateway
`envs/eks` creates, and checkout depended on one NAT in one AZ. The VPC already had
an S3 gateway endpoint, added for ECR layer pulls. No record had weighed a DynamoDB
one; its absence was an omission, not a rejection.

## Options

**A. No endpoint.** Nothing to maintain. Order writes ride the NAT: a single-AZ
dependency on the checkout path, and $0.045/GB, negligible at a session's volume.

**B. Gateway endpoint, default (full-access) policy.** Free, no app change: the SDK
resolves the same name and the route table's prefix-list route carries the packets.
Removes the NAT from the path, scopes nothing.

**C. Gateway endpoint, table-scoped policy (chosen).** B, plus a policy that bounds
any credential inside the VPC to the orders table, whatever its IAM allows. Costs a
second list of tables and actions to keep in step with the IRSA role.

**D. Interface endpoint (PrivateLink).** About $7/mo per AZ plus per GB; earns its
price only for callers outside the VPC (on-prem, peered VPCs). None exist.

**E. C, plus `aws:SourceVpce` on the IRSA role.** The role works only through the
endpoint. Breaks every caller outside the VPC — CI, a laptop, a debug session — for
little gain on an ephemeral cluster.

## Decision

The options were put with C recommended and E advised against. The architect asked
"if i want to add the dynamo endpoint, i just do the same as s3 endpoint?", then
chose the policy: "give me table scoped for the dynamo endpoint". Gateway over
interface (D) and leaving out E were recommendations the architect did not put as
separate choices.

## Consequences

- Order writes no longer depend on the NAT gateway; `DYNAMODB_ENDPOINT` stays empty on
  every target, since a gateway endpoint changes routing, not DNS.
- The endpoint policy and order-service's IRSA policy (`envs/eks/main.tf`) list the
  same actions on the same table. A change to one is incomplete without the other.
- The endpoint lives in `envs/foundation`, which outlives every cluster; it bills
  nothing, so it carries no meter, unlike the NAT kept in `envs/eks`.
- The k3s box reaches DynamoDB through it too, on the public route table, so the
  policy is exercised on every k3s run, not only on EKS.

## Outcome

- `8849776` added the endpoint policy and the `dynamodb_table_arns` input; applied in
  `envs/foundation` on 2026-12-01. `vpce-0f8df7ad553a0a4e2` is `available` on both
  route tables with the table-scoped policy, read back with `aws ec2
  describe-vpc-endpoints`.
- `make -C deploy k3s-gate2` green after the apply, as reported by the architect on
  2026-12-01: order writes from the public route table pass the endpoint policy.
- Not yet exercised: the private route table, which only EKS with `private_nodes`
  uses. The next EKS Gate 3a is its proof.
