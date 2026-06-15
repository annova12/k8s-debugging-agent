# Skill: k8s-troubleshooting-flow

This skill provides the systematic debugging methodology for Kubernetes workloads.
It is cluster-agnostic — works on EKS, GKE, AKS, Rancher, bare metal, k3s, OpenShift.

---

## Golden Rules

1. **NEVER hardcode URLs** — always discover Prometheus/Alertmanager at runtime
2. **NEVER assume namespace** — always confirm with kubectl config
3. **Always check `--previous` logs** for CrashLoopBackOff
4. **Events disappear after ~1 hour** — check them first, before anything else
5. **Graceful fallback** — if no monitoring stack found, use kubectl-only mode

---

## Pre-Flight Checklist (Run Before Every Investigation)

```bash
# Confirm cluster identity
kubectl config current-context
kubectl cluster-info 2>/dev/null | head -2

# Confirm access rights
kubectl auth can-i get pods --all-namespaces
kubectl auth can-i get events --all-namespaces

# Discover monitoring stack (critical step)
kubectl get svc -A | grep -E "prometheus|alertmanager|loki|grafana|thanos|mimir"
```

---

## Prometheus URL Discovery — Step by Step

### Method 1: Auto-discover via jq (preferred)

```bash
kubectl get svc -A -o json | jq -r '
  .items[] |
  select(
    (.metadata.name | test("prometheus"; "i")) and
    (.metadata.name | test("pushgateway|blackbox|adapter|node-exporter|kube-state"; "i") | not)
  ) |
  "http://\(.metadata.name).\(.metadata.namespace).svc.cluster.local:\(.spec.ports[0].port)"
'
```

### Method 2: Quick grep

```bash
kubectl get svc -A | grep -E "prometheus" | grep -v "pushgateway\|blackbox\|adapter\|exporter"
```

### Method 3: Test known patterns

```bash
# Try these in order until one works (HTTP 200 = found it)
for url in \
  "http://prometheus-operated.monitoring.svc.cluster.local:9090" \
  "http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090" \
  "http://prometheus-server.monitoring.svc.cluster.local:80" \
  "http://prometheus-operated.cattle-monitoring-system.svc.cluster.local:9090" \
  "http://prometheus-k8s.openshift-monitoring.svc.cluster.local:9090" \
  "http://prometheus.monitoring.svc.cluster.local:9090"; do
  STATUS=$(curl -s --max-time 3 -o /dev/null -w "%{http_code}" "${url}/-/healthy" 2>/dev/null)
  if [ "$STATUS" = "200" ]; then
    echo "FOUND: ${url}"
    break
  fi
done
```

---

## Alertmanager URL Discovery

```bash
kubectl get svc -A -o json | jq -r '
  .items[] |
  select(.metadata.name | test("alertmanager"; "i")) |
  "http://\(.metadata.name).\(.metadata.namespace).svc.cluster.local:\(.spec.ports[0].port)"
'
```

Common patterns:

| Stack | URL Pattern |
|-------|------------|
| kube-prometheus-stack | `http://kube-prometheus-stack-alertmanager.monitoring.svc.cluster.local:9093` |
| prometheus-operator | `http://alertmanager-operated.monitoring.svc.cluster.local:9093` |
| Rancher monitoring | `http://alertmanager-operated.cattle-monitoring-system.svc.cluster.local:9093` |

---

## Loki URL Discovery

```bash
kubectl get svc -A -o json | jq -r '
  .items[] |
  select(
    (.metadata.name | test("loki"; "i")) and
    (.metadata.name | test("grafana"; "i") | not)
  ) |
  "http://\(.metadata.name).\(.metadata.namespace).svc.cluster.local:\(.spec.ports[0].port)"
'
```

---

## Decision Tree

```
START: User reports pod issue
       │
       ▼
   Pre-Flight: Confirm cluster context + discover monitoring
       │
       ▼
   kubectl get pod -o wide
       │
       ├── PENDING ──────────────────────────────────────────────►
       │                                                          │
       │   kubectl describe pod → look at Events                 │
       │   ├── Insufficient CPU/Memory?                          │
       │   │     → kubectl describe nodes | grep -A5 Allocated   │
       │   ├── Unschedulable (taint/affinity)?                   │
       │   │     → kubectl get nodes --show-labels               │
       │   ├── PVC not bound?                                     │
       │   │     → kubectl get pvc -n <ns>                       │
       │   └── Resource quota exceeded?                          │
       │         → kubectl describe resourcequota -n <ns>        │
       │                                                          │
       ├── CRASHLOOPBACKOFF ────────────────────────────────────►
       │                                                          │
       │   kubectl logs --previous --tail=150                    │
       │   ├── Exit code 137? → OOMKilled                        │
       │   │     → Check memory limit vs Prometheus usage        │
       │   ├── Exit code 1/2? → App crash                       │
       │   │     → Check logs for error/panic/exception          │
       │   ├── Exit code 0? → Unexpected exit                    │
       │   │     → Check app entrypoint/CMD                      │
       │   └── Exit code 126/127? → Command not found           │
       │         → Check image entrypoint                        │
       │                                                          │
       ├── OOMKILLED ──────────────────────────────────────────►
       │                                                          │
       │   Prometheus: container_memory_working_set_bytes        │
       │   vs kube_pod_container_resource_limits{resource="memory"}
       │   → Increase memory limit in deployment spec            │
       │                                                          │
       ├── IMAGEPULLBACKOFF ──────────────────────────────────►
       │                                                          │
       │   kubectl describe pod → Events section                 │
       │   ├── Image not found? → Fix image tag/name            │
       │   ├── Auth error? → Check imagePullSecrets             │
       │   │     → kubectl get pod -o json | jq .spec.imagePullSecrets
       │   └── Registry unreachable? → Network/firewall issue   │
       │                                                          │
       ├── CREATECONTAINERCONFIGERROR ────────────────────────►
       │                                                          │
       │   kubectl describe pod → look for:                      │
       │   "secret X not found" OR "configmap X not found"      │
       │   → kubectl get secret/configmap <name> -n <ns>        │
       │                                                          │
       ├── TERMINATING (stuck) ─────────────────────────────►   │
       │                                                          │
       │   kubectl get pod -o json | jq .metadata.finalizers    │
       │   → Document finalizers, recommend manual removal       │
       │                                                          │
       └── RUNNING but NOT READY ─────────────────────────────►
                                                                  │
           kubectl describe pod → readiness probe section        │
           kubectl logs → app startup errors                     │
           → Check readiness probe endpoint manually             │
```

---

## PromQL Reference — Universal Queries

These work on ANY Prometheus (kube-prometheus-stack, Victoria, Thanos, Mimir):

```promql
# ── MEMORY ──────────────────────────────────────────────────

# Actual memory usage in bytes
container_memory_working_set_bytes{pod="POD",namespace="NS",container!=""}

# Memory usage as % of limit
(container_memory_working_set_bytes{pod="POD",namespace="NS"}
/ kube_pod_container_resource_limits{pod="POD",namespace="NS",resource="memory"}) * 100

# Memory limit in bytes
kube_pod_container_resource_limits{pod="POD",namespace="NS",resource="memory"}

# Memory request in bytes
kube_pod_container_resource_requests{pod="POD",namespace="NS",resource="memory"}


# ── CPU ─────────────────────────────────────────────────────

# CPU usage in cores (5m avg)
rate(container_cpu_usage_seconds_total{pod="POD",namespace="NS",container!=""}[5m])

# CPU usage as % of limit
rate(container_cpu_usage_seconds_total{pod="POD",namespace="NS"}[5m])
/ kube_pod_container_resource_limits{pod="POD",namespace="NS",resource="cpu"} * 100

# CPU throttling % (high = need more CPU limit)
rate(container_cpu_throttled_seconds_total{pod="POD",namespace="NS"}[5m])
/ rate(container_cpu_usage_seconds_total{pod="POD",namespace="NS"}[5m]) * 100


# ── RESTARTS ─────────────────────────────────────────────────

# Total restart count
kube_pod_container_status_restarts_total{pod="POD",namespace="NS"}

# Restart increase over 1 hour
increase(kube_pod_container_status_restarts_total{pod="POD",namespace="NS"}[1h])

# Restart increase over 24 hours
increase(kube_pod_container_status_restarts_total{pod="POD",namespace="NS"}[24h])


# ── FAILURE REASON ───────────────────────────────────────────

# OOMKilled confirmation
kube_pod_container_status_last_terminated_reason{pod="POD",namespace="NS",reason="OOMKilled"}

# Last exit code
kube_pod_container_status_last_terminated_exitcode{pod="POD",namespace="NS"}

# Waiting reason (ImagePullBackOff, CrashLoopBackOff, etc.)
kube_pod_container_status_waiting_reason{pod="POD",namespace="NS"}

# Pod phase
kube_pod_status_phase{pod="POD",namespace="NS"}

# Unschedulable
kube_pod_status_unschedulable{pod="POD",namespace="NS"}


# ── NAMESPACE LEVEL ──────────────────────────────────────────

# All pods with restarts > 0 in namespace
kube_pod_container_status_restarts_total{namespace="NS"} > 0

# All OOMKilled pods in namespace (last 1h)
increase(kube_pod_container_status_restarts_total{namespace="NS"}[1h]) > 0
```

---

## Curl Command Templates for Prometheus API

```bash
PROMETHEUS_URL="http://<discovered>.<ns>.svc.cluster.local:9090"
POD="my-pod-xyz"
NS="production"

# Memory usage
curl -s -G "${PROMETHEUS_URL}/api/v1/query" \
  --data-urlencode "query=container_memory_working_set_bytes{pod=\"${POD}\",namespace=\"${NS}\",container!=\"\"}" \
  | jq '.data.result[] | {container: .metric.container, bytes: (.value[1] | tonumber), MB: ((.value[1] | tonumber) / 1048576 | round)}'

# OOMKilled check
curl -s -G "${PROMETHEUS_URL}/api/v1/query" \
  --data-urlencode "query=kube_pod_container_status_last_terminated_reason{pod=\"${POD}\",namespace=\"${NS}\",reason=\"OOMKilled\"}" \
  | jq 'if .data.result | length > 0 then "OOMKilled CONFIRMED" else "Not OOMKilled" end'

# Restarts in last 24h
curl -s -G "${PROMETHEUS_URL}/api/v1/query" \
  --data-urlencode "query=increase(kube_pod_container_status_restarts_total{pod=\"${POD}\",namespace=\"${NS}\"}[24h])" \
  | jq '.data.result[] | {container: .metric.container, restarts_24h: .value[1]}'

# CPU throttling %
curl -s -G "${PROMETHEUS_URL}/api/v1/query" \
  --data-urlencode "query=rate(container_cpu_throttled_seconds_total{pod=\"${POD}\",namespace=\"${NS}\"}[5m]) / rate(container_cpu_usage_seconds_total{pod=\"${POD}\",namespace=\"${NS}\"}[5m]) * 100" \
  | jq '.data.result[] | {container: .metric.container, throttle_pct: .value[1]}'
```

---

## Alertmanager API Reference

```bash
ALERTMANAGER_URL="http://<discovered>.<ns>.svc.cluster.local:9093"
NS="production"
POD="my-pod-xyz"

# All firing alerts (clean output)
curl -s "${ALERTMANAGER_URL}/api/v2/alerts" \
  | jq '[.[] | select(.status.state=="active")] |
    map({
      alert: .labels.alertname,
      namespace: .labels.namespace,
      pod: (.labels.pod // "n/a"),
      severity: .labels.severity,
      summary: .annotations.summary,
      firing_since: .startsAt
    })'

# Alerts for specific namespace
curl -s "${ALERTMANAGER_URL}/api/v2/alerts" \
  | jq --arg ns "${NS}" \
    '[.[] | select(.labels.namespace==$ns and .status.state=="active")] |
    map({alert: .labels.alertname, severity: .labels.severity, summary: .annotations.summary})'

# Silenced alerts (useful to know what's being suppressed)
curl -s "${ALERTMANAGER_URL}/api/v2/silences" \
  | jq '[.[] | select(.status.state=="active")] |
    map({comment: .comment, createdBy: .createdBy, endsAt: .endsAt})'
```

---

## Common Gotchas — Hard-Learned Production Experience

| Gotcha | Detail |
|--------|--------|
| Events disappear after ~1h | Check events FIRST before anything else |
| OOMKilled = exit code 137 | Always check `--previous` logs, exit code |
| Pending pods | Check `Allocatable` not `Capacity` on nodes |
| ImagePullBackOff | Check `imagePullSecrets` exists AND has right credentials |
| Multi-container pods | Check ALL container statuses, not just first one |
| Init containers | They fail silently — always check init container logs separately |
| Terminating pods | Finalizers are the #1 cause of stuck termination |
| CrashLoop with exit 0 | App exits cleanly but shouldn't — check CMD/entrypoint |
| CPU throttling | High throttle % with no OOM = need more CPU limit, not memory |
| Readiness vs Liveness | Readiness failure = no traffic, Liveness failure = restart |
| Node pressure evictions | Pod evicted? Check `kubectl describe node` for pressure conditions |
| Ephemeral storage limit | Often overlooked — logs/tmp filling up container disk |

---

## No Monitoring Stack — kubectl-Only Fallback

If no Prometheus or Alertmanager is discovered:

```bash
# Resource usage (requires metrics-server)
kubectl top pod <name> -n <ns>
kubectl top pod <name> -n <ns> --containers

# Check if metrics-server is available
kubectl top nodes 2>&1 | head -3

# Node resource pressure
kubectl describe nodes | grep -A 10 "Conditions:"
kubectl describe nodes | grep -A 5 "Allocated resources"

# Events are your best friend without Prometheus
kubectl get events -n <ns> --sort-by='.lastTimestamp' | tail -40
```

Note in report: "No monitoring stack discovered. Metrics unavailable.
kubectl-based diagnosis only. Consider installing kube-prometheus-stack
for richer debugging capabilities."

---

## Ephemeral Storage Check (Often Missed)

```bash
# Check if pod is hitting ephemeral storage limit
kubectl get pod <name> -n <ns> -o json | jq '
  .spec.containers[] | {
    name: .name,
    ephemeral_storage_request: .resources.requests."ephemeral-storage",
    ephemeral_storage_limit: .resources.limits."ephemeral-storage"
  }
'

# Prometheus metric for ephemeral storage
# container_fs_usage_bytes{pod="POD"} vs container_fs_limit_bytes{pod="POD"}
```

---

## Investigation Time Estimates

| Scenario | Expected Time |
|----------|--------------|
| Single pod CrashLoop (obvious) | 2-3 min |
| Single pod OOMKilled | 3-5 min |
| Pending pod (scheduling) | 2-4 min |
| Namespace-wide issues | 5-10 min |
| Intermittent failure (needs metrics history) | 5-15 min |
| No monitoring stack available | Add 5 min, reduce confidence level |