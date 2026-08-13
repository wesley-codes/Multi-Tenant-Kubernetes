#!/usr/bin/env bash
#
# rebuild-and-validate.sh — one-shot clean rebuild + full validation.
#
# Recreates the cluster from scratch (fixes baked into ready-cluster.sh and
# deploy-platform.sh: 3GB nodes, lean Kyverno, OTel pinned to worker nodes),
# waits for everything to settle, then runs every validation check in order.
#
# Run from the project root:   bash rebuild-and-validate.sh
#
# NOTE: no 'set -e' — the validation section intentionally runs commands that
# are SUPPOSED to fail (rejected namespaces, blocked traffic); we want to see
# those outcomes, not abort on them.
set -uo pipefail

PROFILE="multitenant"
GW="192.168.49.200"

hr(){ echo; echo "==================== $* ===================="; }

# --------------------------------------------------------------------------
hr "REBUILD (this takes ~10-15 min; do not interrupt)"
minikube delete -p "$PROFILE"
./ready-cluster.sh
./deploy-platform.sh

# --------------------------------------------------------------------------
hr "WAIT FOR WORKLOADS TO SETTLE"
kubectl -n kyverno              rollout status deploy/kyverno-admission-controller --timeout=180s || true
kubectl -n team-a-demo          rollout status deploy/team-a-app                   --timeout=180s || true
kubectl -n team-b-demo          rollout status deploy/team-b-app                   --timeout=180s || true
kubectl -n platform-observability rollout status deploy/otel-gateway              --timeout=180s || true
echo "settling 30s for telemetry + daemonset agents..."
sleep 30

# --------------------------------------------------------------------------
hr "1. CLUSTER + SCHEDULING (3 nodes, team labels, pods on right nodes)"
kubectl get nodes -L team
kubectl get pods -A -o wide | grep -E "NAME|team-a-app|team-b-app|otel-"

hr "2. CILIUM IS THE ACTIVE CNI"
kubectl -n kube-system get pods -l k8s-app=cilium

hr "3. KYVERNO POLICIES LOADED"
kubectl get clusterpolicy

hr "4. GATEWAY + ROUTES"
kubectl -n platform-ingress get gateway shared-gateway
kubectl get httproute -A

hr "5. GATEWAY ROUTING WORKS (expect: Hello from team-a / team-b)"
kubectl -n platform-observability run curltest --rm -i --image=curlimages/curl --restart=Never --command -- \
  curl -s --max-time 5 "http://$GW/team-a"; echo
kubectl -n platform-observability run curltest --rm -i --image=curlimages/curl --restart=Never --command -- \
  curl -s --max-time 5 "http://$GW/team-b"; echo

hr "6. NETWORK POLICY: cross-team traffic BLOCKED (expect timeout, exit=28)"
kubectl -n team-b-demo run intruder --rm -i --image=curlimages/curl --restart=Never --command -- \
  curl -s --max-time 6 "http://team-a-app.team-a-demo/"; echo "  -> exit=$?"

hr "7. KYVERNO REJECTIONS (expect all four DENIED)"
echo "--- 7a. namespace missing team label ---"
kubectl create namespace finance 2>&1 | tail -2
echo "--- 7b. namespace name doesn't match team prefix ---"
cat <<'EOF' | kubectl apply -f - 2>&1 | tail -2
apiVersion: v1
kind: Namespace
metadata:
  name: wrongname
  labels:
    team: team-a
EOF
echo "--- 7c. workload targeting another team's node ---"
kubectl apply -f validation/invalid-workload-wrong-node-target.yaml 2>&1 | tail -3
echo "--- 7d. OpenTelemetry log opt-out annotation ---"
kubectl apply -f validation/invalid-otel-opt-out.yaml 2>&1 | tail -3

hr "8. OTEL TELEMETRY (expect team/namespace attributes in the gateway output)"
echo "generating fresh app logs..."
kubectl -n platform-observability run gen --rm -i --image=curlimages/curl --restart=Never --command -- \
  sh -c "curl -s http://$GW/team-a >/dev/null; curl -s http://$GW/team-b >/dev/null" >/dev/null 2>&1
sleep 35
echo "--- team-tagged records reaching the gateway ---"
kubectl -n platform-observability logs deploy/otel-gateway --tail=400 \
  | grep -iE "k8s.namespace.name|team-a-demo|team-b-demo| team: " | head -25

hr "9. CONTROL-PLANE STILL HEALTHY?"
kubectl get nodes

hr "DONE"
