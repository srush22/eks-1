#!/usr/bin/env bash
# Usage: smoke-test.sh <release> <namespace>
# Port-forwards to the service and exercises the critical path end to end.
set -euo pipefail
RELEASE=${1:-orders-api}
NS=${2:-default}
PORT=18080

kubectl -n "$NS" port-forward "svc/$RELEASE" "$PORT:80" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT

for i in $(seq 1 20); do
  curl -fs "http://localhost:$PORT/healthz" >/dev/null && break
  sleep 1
done

echo "-> readiness";   curl -fsS "http://localhost:$PORT/readyz"; echo
echo "-> create order"
ID=$(curl -fsS -X POST -H 'Content-Type: application/json' \
      -d '{"item":"smoke-test","quantity":1}' "http://localhost:$PORT/orders" \
      | sed -E 's/.*"id": ?"([^"]+)".*/\1/')
echo "-> fetch order $ID (database, then cache)"
curl -fsS "http://localhost:$PORT/orders/$ID" | grep -q smoke-test
curl -fsSI "http://localhost:$PORT/orders/$ID" -X GET | grep -qi "x-cache: hit" || echo "   (cache miss: Redis may be degraded)"
echo "-> list orders"
curl -fsS "http://localhost:$PORT/orders?limit=5" | grep -q "$ID"
echo "Smoke test passed"
