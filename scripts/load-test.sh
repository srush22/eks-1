#!/usr/bin/env bash
# Generate load to watch the HPA scale out:  kubectl get hpa -n <ns> -w
set -euo pipefail
NS=${1:-orders-local}
kubectl -n "$NS" run load --rm -i --restart=Never --image=busybox:1.36 -- /bin/sh -c \
  'while true; do wget -q -O- --post-data="{\"item\":\"load\",\"quantity\":1}" \
   --header="Content-Type: application/json" http://orders-api/orders >/dev/null; done'
