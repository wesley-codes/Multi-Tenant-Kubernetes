#!/usr/bin/env bash
#
# deploy-platform.sh — apply all platform manifests and install Kyverno.
#
# Run AFTER ready-cluster.sh (or on an already-bootstrapped cluster).
# Safe to re-run.
#
set -euo pipefail

PROFILE="multitenant"
KYVERNO_VERSION="v1.13.4"

kubectl config use-context "${PROFILE}"

echo "==> [1/6] Node labels (scheduling domains)"
kubectl apply -f manifests/nodes/

echo "==> [2/6] Namespaces"
kubectl apply -f manifests/namespaces/

echo "==> [3/6] Gateway (LB pool, Gateway, HTTPRoutes)"
kubectl apply -f manifests/gateway/lb-ippool.yaml
kubectl apply -f manifests/gateway/gateway.yaml
kubectl apply -f manifests/gateway/httproutes.yaml

echo "==> [4/6] Team apps"
kubectl apply -f manifests/apps/

echo "==> [5/6] Kyverno"
if ! kubectl -n kyverno get deploy kyverno-admission-controller >/dev/null 2>&1; then
  helm repo add kyverno https://kyverno.github.io/kyverno/ 2>/dev/null || true
  helm repo update kyverno
  helm upgrade --install kyverno kyverno/kyverno \
    --namespace kyverno \
    --create-namespace \
    --version "${KYVERNO_VERSION}" \
    --wait --timeout 5m
else
  echo "    Kyverno already installed, skipping."
fi

echo "==> [6/6] Policies"
kubectl apply -f manifests/policies/

echo ""
echo "==> Waiting for team apps to be ready"
kubectl -n team-a-demo rollout status deploy/team-a-app --timeout=120s
kubectl -n team-b-demo rollout status deploy/team-b-app --timeout=120s

echo ""
echo "==> Waiting for Gateway to get an address"
kubectl -n platform-ingress wait --for=condition=Programmed gateway/shared-gateway --timeout=120s 2>/dev/null || true

GATEWAY_IP="$(kubectl -n platform-ingress get gateway shared-gateway -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)"
if [[ -z "${GATEWAY_IP}" ]]; then
  GATEWAY_IP="$(kubectl -n platform-ingress get svc -l 'gateway.networking.k8s.io/gateway-name=shared-gateway' -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
fi

echo ""
echo "==> Platform deployed."
kubectl get nodes -L team
kubectl get gateway -n platform-ingress
kubectl get httproute -A
kubectl get clusterpolicy

if [[ -n "${GATEWAY_IP}" ]]; then
  echo ""
  echo "Test routes:"
  echo "  curl -s http://${GATEWAY_IP}/team-a"
  echo "  curl -s http://${GATEWAY_IP}/team-b"
else
  echo ""
  echo "Gateway IP not yet assigned. Check with:"
  echo "  kubectl -n platform-ingress get gateway shared-gateway"
fi
