# Multi-Tenant Kubernetes Platform

A small, laptop-runnable Kubernetes platform for two application teams (`team-a`
and `team-b`), demonstrating workload isolation, policy governance, secure
network defaults, shared ingress, and centralized telemetry.

The platform is built on a 3-node Minikube cluster with **Cilium** as the CNI,
**Gateway API** for ingress, **Kyverno** for policy enforcement, Cilium
**default-deny** network policy, and an **OpenTelemetry** agent + gateway
pipeline for logs and metrics.

---

## Architecture

### Scheduling domains (3 nodes)

| Node              | Role          | `team` label | Runs                                   |
|-------------------|---------------|--------------|----------------------------------------|
| `multitenant`     | control-plane | `system`     | API server, etcd, Kyverno, Cilium ops  |
| `multitenant-m02` | worker        | `team-a`     | `team-a-app`, an OTel agent            |
| `multitenant-m03` | worker        | `team-b`     | `team-b-app`, OTel agent, OTel gateway |

Team workloads are pinned to their node with `nodeSelector: team=<team>`. Shared
platform components carry `team: system` labels so they are distinguishable from
team workloads.

### Namespaces

| Namespace                | Owner / intent                          |
|--------------------------|-----------------------------------------|
| `team-a-demo`            | team-a application workloads            |
| `team-b-demo`            | team-b application workloads            |
| `platform-ingress`       | shared Gateway API entry point          |
| `platform-observability` | OpenTelemetry collectors                |
| `kyverno`                | policy engine                           |

### Request & telemetry flow

```
                 ┌─────────────────────────────┐
   client  ──►   │  shared-gateway (Cilium)     │   192.168.49.200
                 │  /team-a  ──► team-a-app      │
                 │  /team-b  ──► team-b-app      │
                 └─────────────────────────────┘

   team-a-app (m02) ─logs/metrics─► OTel agent (m02) ┐
                                                      ├─OTLP─► OTel gateway ─► debug
   team-b-app (m03) ─logs/metrics─► OTel agent (m03) ┘        (m03)          exporter
```

- **Ingress:** a single `Gateway` (`shared-gateway`) with two `HTTPRoute`s routes
  `/team-a` and `/team-b` to the respective app services. Classic Ingress is not used.
- **Network:** each team namespace is **default-deny**; only the Cilium gateway
  proxy (`fromEntities: ingress`) may reach the apps. Cross-team pod-to-pod
  traffic is dropped.
- **Policy:** Kyverno validates every namespace/pod at admission time.
- **Telemetry:** a per-node OTel **agent** (DaemonSet) scrapes container logs
  (`filelog`) and node/pod metrics (`kubeletstats`), enriches them with team and
  namespace metadata (`k8sattributes`), and forwards over OTLP to a central OTel
  **gateway**, which prints them via the `debug` exporter.

---

## Prerequisites

- Docker Desktop (allocate at least ~9 GB RAM / 6 CPUs)
- `minikube` (tested with v1.35)
- `kubectl`
- `helm`
- `cilium` CLI

---

## Quick start

```bash
# 1. Create the 3-node cluster, install Cilium + Gateway API, label nodes
./ready-cluster.sh

# 2. Deploy the whole platform (namespaces, apps, gateway, Kyverno, policies,
#    network policies, OpenTelemetry)
./deploy-platform.sh
```

To rebuild from scratch and run the full validation suite in one pass:

```bash
bash rebuild-and-validate.sh 2>&1 | tee validation-run.txt
```

---

## Repository layout

```
manifests/
  nodes/            node-labels.yaml            scheduling-domain labels
  namespaces/       one file per namespace
  apps/             team-a-app.yaml, team-b-app.yaml   http-echo deployments + services
  gateway/          lb-ippool.yaml, gateway.yaml, httproutes.yaml
  policies/         policies.yaml               4 Kyverno ClusterPolicies
  network-policies/ default-deny.yaml           CiliumNetworkPolicy per team ns
  observability/    gateway-collector.yaml, agent-collector.yaml
validation/         invalid-*.yaml              deliberately-bad manifests for testing
ready-cluster.sh    cluster bootstrap
deploy-platform.sh  platform deploy (idempotent)
rebuild-and-validate.sh   one-shot rebuild + full validation
```

---

## Component details

### Cilium
Installed with `kubeProxyReplacement=true`, `gatewayAPI.enabled=true`, and
`l7Proxy=true`. kube-proxy is removed after install since Cilium replaces it in
eBPF. Gateway API CRDs (experimental channel) are applied *before* Cilium so it
can watch them.

### Gateway API
`shared-gateway` (gatewayClassName `cilium`) exposes an HTTP listener that admits
routes from namespaces labeled `purpose: application`. `team-a-route` and
`team-b-route` (in their team namespaces) attach to it and forward `/team-a` and
`/team-b` to the app services.

### Kyverno policies (`manifests/policies/policies.yaml`)
Installed **lean** — admission controller only (background, reports, and cleanup
controllers disabled) to keep the control-plane light. Four `ClusterPolicy`
objects, `validationFailureAction: Enforce`:

1. **require-team-label** — every namespace (except `kube-*`, `default`,
   `local-path-storage`) must carry a non-empty `team` label.
2. **require-namespace-team-prefix** — a namespace's name must start with its
   `team` label (skipped for `team=system`).
3. **restrict-pod-to-node** — a pod may only target its own team's node. The
   policy looks up the namespace's `team` label via an `apiCall` context (the
   trustworthy source of truth) and denies if the pod's `nodeSelector.team`
   differs.
4. **block-otel-log-optout** — rejects the `opentelemetry.io/exclude-logs: "true"`
   annotation on Pods or Namespaces.

### Cilium default-deny (`manifests/network-policies/default-deny.yaml`)
One `CiliumNetworkPolicy` per team namespace. `endpointSelector: {}` selects all
pods; the presence of an `ingress` section flips the namespace to default-deny.
Only `fromEntities: ingress` (the Cilium gateway proxy) is allowed in, so the
gateway path works while direct cross-team traffic is dropped.

### OpenTelemetry
- **Agent** (`agent-collector.yaml`) — DaemonSet on the worker nodes.
  `filelog` reads container logs (excluding the collectors' own logs to avoid a
  feedback loop), `kubeletstats` reads metrics, `k8sattributes` stamps
  `k8s.namespace.name` and the namespace's `team` label onto every record, and
  the `otlp` exporter ships to the gateway.
- **Gateway** (`gateway-collector.yaml`) — single Deployment. Receives OTLP,
  batches, and prints via the `debug` exporter (visible with `kubectl logs`).

---

## Validation

All checks below are run in order by `rebuild-and-validate.sh`; they can also be
run individually.

### Cluster & scheduling
```bash
kubectl get nodes -L team
kubectl get pods -A -o wide | grep -E "team-a-app|team-b-app|otel-"
```
Expect 3 `Ready` nodes labeled `system` / `team-a` / `team-b`, `team-a-app` on
`m02`, `team-b-app` on `m03`.

### Cilium is the active CNI
```bash
kubectl -n kube-system get pods -l k8s-app=cilium
```
Three `cilium-*` pods `Running`.

### Gateway API
```bash
kubectl -n platform-ingress get gateway shared-gateway   # PROGRAMMED=True
kubectl get httproute -A
curl -s http://192.168.49.200/team-a                     # Hello from team-a
curl -s http://192.168.49.200/team-b                     # Hello from team-b
```
> On macOS with the Docker driver, the LoadBalancer IP (`192.168.49.200`) is not
> directly reachable from the host. Either run `minikube tunnel -p multitenant`,
> or curl from inside the cluster:
> ```bash
> kubectl -n platform-observability run c --rm -i --image=curlimages/curl \
>   --restart=Never --command -- curl -s http://192.168.49.200/team-a
> ```

### Kyverno (all four should be rejected)
```bash
kubectl get clusterpolicy                                    # 4 policies, READY=True
kubectl create namespace finance                             # rejected: needs team label
kubectl apply -f - <<'EOF'                                   # rejected: naming convention
apiVersion: v1
kind: Namespace
metadata: { name: wrongname, labels: { team: team-a } }
EOF
kubectl apply -f validation/invalid-workload-wrong-node-target.yaml  # rejected: wrong node
kubectl apply -f validation/invalid-otel-opt-out.yaml               # rejected: log opt-out
```

### Cilium network policy
```bash
kubectl get ciliumnetworkpolicy -A                           # default-deny in both team ns

# ALLOWED: gateway -> app  (returns the greeting)
kubectl -n platform-observability run c --rm -i --image=curlimages/curl \
  --restart=Never --command -- curl -s --max-time 5 http://192.168.49.200/team-a

# BLOCKED: team-b pod -> team-a app directly (times out, exit=28)
kubectl -n team-b-demo run intruder --rm -i --image=curlimages/curl \
  --restart=Never --command -- curl -s --max-time 6 http://team-a-app.team-a-demo/
```

### OpenTelemetry
```bash
# generate some app traffic, then read the gateway's telemetry
kubectl -n platform-observability logs deploy/otel-gateway --since=120s \
  | grep -E "k8s.namespace.name: Str|-> team: Str" | sort | uniq -c
```
Expect records tagged with `k8s.namespace.name: Str(team-a-demo)` /
`Str(team-b-demo)` and `team: Str(team-a)` / `Str(team-b)` — logs and metrics
from both teams, each identifying its producer.

---

## Trade-offs & simplifications

- **Lean Kyverno.** Only the admission controller runs (background/reports/cleanup
  controllers disabled). Validation policies are enforced at admission and don't
  need the others, which keeps the small control-plane node stable. Policy
  reports would need those controllers re-enabled.
- **`failurePolicy: Fail`.** Kyverno's webhook blocks operations when the engine
  is unreachable — safe (fail-closed) but an availability risk: if Kyverno is
  down, workload creation is blocked. A production setup would run Kyverno HA
  (≥2 replicas) or use `failurePolicy: Ignore` for non-critical policies.
- **OpenTelemetry runs on worker nodes only.** The 2-CPU control-plane node
  can't host collectors on top of etcd + API server + Cilium without starving.
  Consequently, system-node logs/metrics aren't collected — acceptable here since
  the team workloads (the point of the exercise) live on the workers.
- **Ingress-only network policy.** Namespaces are default-deny on *ingress*;
  egress is left open to avoid the extra complexity of allow-listing DNS and
  return traffic. Tightening egress is a natural next step.
- **`debug` exporter, no backend.** Telemetry is printed to the gateway's stdout
  rather than shipped to Loki/Prometheus/Tempo. This satisfies the "lightweight
  local backend" allowance and keeps the footprint small.
- **Single gateway replica.** No collector HA; fine for a demo.
- **Traces are not collected** (optional in the brief).
- **Host access on macOS/Docker** requires `minikube tunnel` or an in-cluster
  curl, since the LoadBalancer IP lives on Minikube's internal network.

---

## Resetting

```bash
minikube delete -p multitenant     # tear down
./ready-cluster.sh && ./deploy-platform.sh   # rebuild
```
