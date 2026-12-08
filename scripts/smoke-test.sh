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
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
echo "-> fetch order $ID"
curl -fsS "http://localhost:$PORT/orders/$ID" | grep -q smoke-test
echo "Smoke test passed"
