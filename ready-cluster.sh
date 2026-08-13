#!/usr/bin/env bash
#
# ready-cluster.sh — bootstrap the multi-tenant platform from scratch.
#
# Brings up a 3-node Minikube cluster, installs Cilium (with Gateway API),
# labels the nodes for each scheduling domain, and removes the redundant
# kube-proxy that Cilium replaces. Safe to re-run.
#
# Prerequisites: minikube, kubectl, cilium CLI, docker.
# Host sizing: 3 nodes x 2 CPU x 2048 MiB. Keep other clusters stopped.
set -euo pipefail

PROFILE="multitenant"
CILIUM_VERSION="1.19.1"
GATEWAY_API_VERSION="v1.2.0"

echo "==> [1/4] Starting 3-node Minikube cluster (profile: ${PROFILE})"
# --cni=false: we install Cilium ourselves; do not let minikube install a CNI.
minikube start \
  --profile="${PROFILE}" \
  --nodes=3 \
  --cni=false \
  --driver=docker \
  --kubernetes-version=v1.32.0 \
  --cpus=2 \
  --memory=3072 \
  --host-dns-resolver=false

kubectl config use-context "${PROFILE}"

echo "==> [2/4] Installing Gateway API CRDs (${GATEWAY_API_VERSION}, experimental channel)"
# Cilium's Gateway API support requires these CRDs to exist BEFORE Cilium starts.
# The experimental channel is required because Cilium watches TLSRoute / GRPCRoute.
kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/experimental-install.yaml"

echo "==> [3/4] Installing Cilium ${CILIUM_VERSION} (CNI + Gateway API + kube-proxy replacement)"
if kubectl -n kube-system get daemonset cilium >/dev/null 2>&1; then
  echo "    Cilium already installed, skipping install."
else
  cilium install --version "${CILIUM_VERSION}" \
    --set gatewayAPI.enabled=true \
    --set kubeProxyReplacement=true \
    --set l7Proxy=true
fi
cilium status --wait --wait-duration 5m

echo "==> [4/4] Removing redundant kube-proxy (Cilium replaces it in eBPF)"
kubectl -n kube-system delete ds kube-proxy --ignore-not-found
kubectl -n kube-system delete cm kube-proxy --ignore-not-found

echo ""
echo "==> Cluster is ready."
kubectl get nodes

echo ""
echo "Next: apply the platform manifests (node labels FIRST, then apps):"
echo "  kubectl apply -f manifests/nodes/         # scheduling-domain labels"
echo "  kubectl apply -f manifests/namespaces/"
echo "  kubectl apply -f manifests/apps/"
