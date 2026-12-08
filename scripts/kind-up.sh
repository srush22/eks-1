#!/usr/bin/env bash
# Spin up the whole app on a local kind cluster: build -> load image -> helm install -> smoke test.
set -euo pipefail
cd "$(dirname "$0")/.."
CLUSTER=orders-local

kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --config scripts/kind-config.yaml
docker build -t orders-api:local --build-arg APP_VERSION=local app
kind load docker-image orders-api:local --name "$CLUSTER"

# metrics-server so `kubectl top` and the HPA work locally
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deploy metrics-server --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' || true

helm upgrade --install orders-api helm/orders-api -n orders-local --create-namespace \
  -f helm/orders-api/values-kind.yaml --wait --timeout 3m
helm test orders-api -n orders-local
scripts/smoke-test.sh orders-api orders-local
