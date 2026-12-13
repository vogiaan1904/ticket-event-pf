#!/usr/bin/env bash
# Gate: payment's RDS instance fails over under load, and nothing else notices.
#
# Forces a Multi-AZ failover of payment's instance while buyers are mid-purchase,
# then asserts the queue kept admitting, inventory answered cleanly, no hold
# stranded, no payment was lost, and sales recovered. EKS only; needs GW and the
# Prometheus port-forward on :9090. Plan: docs/plans/2026-11-28-payment-rds-failover.md.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/pg.sh"
NS=ticketbottle
REGION=${EKS_REGION:-us-east-1}
DB_ID=${EKS_CLUSTER:-ticketbottle-eks}-payment
GW=${GW:?set GW to the ALB url, e.g. http://<alb>/api}
PROM=${PROM:-http://localhost:9090}
OUT=${OUT:-/tmp/gate-rds-failover}
# Long enough that the failover (1-2m) and the 2m recovery window after it both
# land inside the load. TOTAL is sized so inventory cannot sell out first.
DURATION=${DURATION:-7m}
VUS=${VUS:-20}
TOTAL=${TOTAL:-5000}
# Recovered means the confirm rate in the second minute after `available` is at
# least this fraction of the minute before the failover.
RECOVERY_RATIO=${RECOVERY_RATIO:-0.8}
OUTBOX_MAX_RETRIES=${OUTBOX_MAX_RETRIES:-5}
TCID_FILE=$OUT/ticketclass

psql() { pg "$1" -tAc "$2" | tr -d '[:space:]'; }
prom() {
  curl -fsS "$PROM/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$2" |
    jq -r '.data.result[] | "\(.metric | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"'
}
utc() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
fail() { echo "GATE RDS-FAILOVER FAILED: $1"; exit 1; }
FAILED=()
check() { if [ "$2" = ok ]; then echo "  PASS  $1"; else echo "  FAIL  $1: $2"; FAILED+=("$1"); fi; }

echo "== 0. preflight =="
mkdir -p "$OUT"
! kubectl -n $NS get statefulset postgres >/dev/null 2>&1 || fail "an in-cluster postgres exists: this gate is for EKS on RDS"
read -r STATUS MULTI_AZ <<<"$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].[DBInstanceStatus,MultiAZ]' --output text)"
[ "$STATUS" = available ] || fail "$DB_ID is '$STATUS', not available"
[ "$MULTI_AZ" = True ] || fail "$DB_ID is not Multi-AZ: --force-failover would be refused"
curl -fsS "$PROM/-/ready" >/dev/null || fail "no Prometheus at $PROM: run the port-forward to :9090"
echo "  $DB_ID available, Multi-AZ; Prometheus at $PROM"

echo "== 1. start a sustained purchase load =="
rm -f "$TCID_FILE"
LOAD_START=$(date +%s)
VUS=$VUS TOTAL=$TOTAL DURATION=$DURATION TCID_FILE=$TCID_FILE \
  "$HERE/gate4a-load.sh" > "$OUT/load.log" 2>&1 &
LOAD_PID=$!

echo "== 2. wait until purchases are in flight =="
# Inject on the sold counter moving, not a stopwatch: a fault that misses real
# work proves nothing.
SOLD=0
for i in $(seq 1 120); do
  if [ -s "$TCID_FILE" ]; then
    TCID=$(cat "$TCID_FILE")
    SOLD=$(psql ticketbottle_inventory "SELECT sold FROM ticket_class WHERE id='$TCID';" 2>/dev/null || echo 0)
    echo "   [$i] sold=${SOLD:-0}"
    [ "${SOLD:-0}" -ge 5 ] && break
  else
    echo "   [$i] waiting for the load to seed its ticket class..."
  fi
  sleep 2
done
[ "${SOLD:-0}" -ge 5 ] || fail "load never got going (sold=${SOLD:-0}); $DB_ID was NOT failed over. See $OUT/load.log"
# The baseline minute must be all load, not seeding.
sleep 60

echo "== 3. force a failover of $DB_ID =="
FAIL_TS=$(date +%s)
aws rds reboot-db-instance --region "$REGION" --db-instance-identifier "$DB_ID" --force-failover >/dev/null
echo "  failover requested at $(utc "$FAIL_TS")"
SEEN_DOWN=no
for i in $(seq 1 120); do
  STATUS=$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$DB_ID" \
    --query 'DBInstances[0].DBInstanceStatus' --output text)
  [ "$STATUS" != available ] && SEEN_DOWN=yes
  [ "$SEEN_DOWN" = yes ] && [ "$STATUS" = available ] && break
  sleep 5
done
[ "$SEEN_DOWN" = yes ] && [ "$STATUS" = available ] || fail "$DB_ID did not go through a reboot and back (last '$STATUS')"
END_TS=$(date +%s)
W=$((END_TS - FAIL_TS))
echo "  available again at $(utc "$END_TS"): outage window ${W}s"

echo "== 4. hold the load through the recovery window =="
LEFT=$((END_TS + 120 - $(date +%s)))
[ "$LEFT" -le 0 ] || sleep "$LEFT"
kill -0 $LOAD_PID 2>/dev/null || fail "the load ended before $(utc $((END_TS + 120))): raise DURATION"
REC_TS=$(date +%s)
wait $LOAD_PID || true   # the load script's own verdict is not this gate's
LOAD_END=$(date +%s)

echo "== 5. record what the outage produced =="
prom "sum by (service, code) (increase(tb_grpc_requests_total{service=~\"payment-service|order-service|app-gateway\"}[${W}s]))" \
  "$END_TS" | tee "$OUT/codes.txt"
grep -q "code=INTERNAL" "$OUT/codes.txt" &&
  echo "  FINDING: the outage produced INTERNAL, which pages; plan task 3 says to draft the mapping decision"
echo "  outbox publish lag p99 over the window: $(prom \
  "histogram_quantile(0.99, sum by (le) (rate(tb_outbox_publish_lag_seconds_bucket[${W}s])))" "$END_TS" | awk '{print $2}')s"
kubectl -n $NS logs deploy/outbox-relay --since-time="$(utc "$FAIL_TS")" > "$OUT/outbox-relay.log" 2>&1 || true
echo "  outbox-relay listener events: $(grep -ciE 'listener error|reconnect' "$OUT/outbox-relay.log" || true) (see $OUT/outbox-relay.log)"
kubectl -n $NS logs deploy/payment-webhook --since-time="$(utc "$FAIL_TS")" > "$OUT/payment-webhook.log" 2>&1 || true
echo "  rds load: payment $("$HERE/rds-load.sh" payment "$(utc "$LOAD_START")" "$(utc "$LOAD_END")")"
echo "            inventory $("$HERE/rds-load.sh" inventory "$(utc "$LOAD_START")" "$(utc "$LOAD_END")")"

echo "== 6. wait for every unpaid hold to expire =="
# 6m30s of hold, plus a minute for the expiry worker's tick and a margin.
sleep 480

echo "== 7. assert =="
T="ticket_class_id='$TCID'"
GAPS=$(psql ticketbottle_inventory "SELECT count(*) FROM generate_series(to_timestamp($FAIL_TS),
  to_timestamp($END_TS) - interval '15 seconds', interval '15 seconds') b WHERE NOT EXISTS
  (SELECT 1 FROM reservation WHERE $T AND created_at >= b AND created_at < b + interval '15 seconds');")
[ "${GAPS:-1}" -eq 0 ] && check "queue admitted through the window" ok ||
  check "queue admitted through the window" "$GAPS 15s buckets with no new reservation"

BAD=$(prom "sum(increase(tb_grpc_requests_total{service=\"inventory-service\",code!~\"OK|FAILED_PRECONDITION\"}[${W}s]))" \
  "$END_TS" | awk '{print $2}')
[ "$(printf '%.0f' "${BAD:-0}")" -eq 0 ] && check "inventory answered only OK or FAILED_PRECONDITION" ok ||
  check "inventory answered only OK or FAILED_PRECONDITION" "${BAD} other replies in the window"

STUCK=$(psql ticketbottle_inventory "SELECT count(*) FROM reservation WHERE $T AND status='ACTIVE'
  AND expires_at < now() - interval '90 seconds';")
DRIFT=$(psql ticketbottle_inventory "SELECT t.reserved - COALESCE((SELECT sum(qty) FROM reservation
  WHERE $T AND status='ACTIVE'), 0) FROM ticket_class t WHERE t.id='$TCID';")
[ "$STUCK" -eq 0 ] && [ "$DRIFT" -eq 0 ] && check "no hold stranded" ok ||
  check "no hold stranded" "$STUCK ACTIVE past expiry; reserved differs from ACTIVE holds by $DRIFT"

# A CONFIRMED reservation stands in for a completed order: orders live in
# DynamoDB, and ConfirmOrder confirms inventory before it completes the order.
pg ticketbottle_payment -tAc "SELECT \"orderCode\" FROM payments WHERE status='COMPLETED'
  AND \"createdAt\" >= to_timestamp($LOAD_START);" | sort -u > "$OUT/paid.txt"
pg ticketbottle_inventory -tAc "SELECT order_code FROM reservation WHERE $T AND status='CONFIRMED';" |
  sort -u > "$OUT/confirmed.txt"
LOST=$(comm -23 "$OUT/paid.txt" "$OUT/confirmed.txt" | grep -c . || true)
EXHAUSTED=$(psql ticketbottle_payment "SELECT count(*) FROM outbox WHERE \"publishedAt\" IS NULL
  AND \"retryCount\" >= $OUTBOX_MAX_RETRIES;")
UNPUB=$(psql ticketbottle_payment "SELECT count(*) FROM outbox WHERE \"publishedAt\" IS NULL
  AND \"createdAt\" < now() - interval '2 minutes';")
[ "$LOST" -eq 0 ] && [ "$EXHAUSTED" -eq 0 ] && [ "$UNPUB" -eq 0 ] && check "no payment lost" ok ||
  check "no payment lost" "$LOST paid without a confirmed ticket ($OUT/paid.txt vs confirmed.txt); $EXHAUSTED outbox rows exhausted, $UNPUB unpublished"

RATES=$(psql ticketbottle_inventory "SELECT
  count(*) FILTER (WHERE updated_at >= to_timestamp($FAIL_TS - 60) AND updated_at < to_timestamp($FAIL_TS)) || ':' ||
  count(*) FILTER (WHERE updated_at >= to_timestamp($END_TS + 60) AND updated_at < to_timestamp($END_TS + 120))
  FROM reservation WHERE $T AND status='CONFIRMED';")
BEFORE=${RATES%%:*}; AFTER=${RATES##*:}
python3 -c "import sys; b, a, r = map(float, sys.argv[1:]); sys.exit(0 if b > 0 and a >= r * b else 1)" \
  "$BEFORE" "$AFTER" "$RECOVERY_RATIO" && check "sales recovered" ok ||
  check "sales recovered" "$AFTER confirms in the second minute after available, against $BEFORE in the minute before"

echo
echo "window $(utc "$FAIL_TS") -> $(utc "$END_TS") (${W}s); load to $(utc "$REC_TS"); artifacts in $OUT"
[ ${#FAILED[@]} -eq 0 ] || fail "${#FAILED[@]} check(s): ${FAILED[*]}"
echo "GATE RDS-FAILOVER PASSED: $DB_ID failed over in ${W}s under load; the queue admitted,
  inventory answered cleanly, no hold stranded, no payment lost, sales recovered."
