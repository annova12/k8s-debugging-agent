#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh — k8s Debugging Agent Setup
# Works with: Prometheus + Grafana + Alertmanager (any cluster)
# Author: k8s-debugging-agent
# =============================================================================

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1"; }
section() { echo -e "\n${CYAN}━━━ $1 ━━━${NC}"; }

CONFIG_DIR="${HOME}/.config/k8s-debugger"
CONFIG_FILE="${CONFIG_DIR}/env"

# =============================================================================
# SECTION 1: Banner
# =============================================================================
echo -e "${CYAN}"
echo "  ╔══════════════════════════════════════════════════════╗"
echo "  ║     k8s Debugging Agent — Bootstrap Setup           ║"
echo "  ║     Prometheus + Grafana + Alertmanager             ║"
echo "  ╚══════════════════════════════════════════════════════╝"
echo -e "${NC}"

# =============================================================================
# SECTION 2: Check Required Tools
# =============================================================================
section "Checking Required Tools"

MISSING=()
for cmd in kubectl curl jq; do
  if command -v "$cmd" &>/dev/null; then
    success "$cmd found — $(command -v $cmd)"
  else
    error "$cmd NOT found"
    MISSING+=("$cmd")
  fi
done

if [ ${#MISSING[@]} -gt 0 ]; then
  error "Missing tools: ${MISSING[*]}"
  echo ""
  echo "Install them:"
  echo "  kubectl → https://kubernetes.io/docs/tasks/tools/"
  echo "  curl    → sudo apt install curl  OR  brew install curl"
  echo "  jq      → sudo apt install jq    OR  brew install jq"
  exit 1
fi

# =============================================================================
# SECTION 3: Check kubectl Context
# =============================================================================
section "Checking Kubernetes Cluster Access"

CONTEXT=$(kubectl config current-context 2>/dev/null || echo "none")
if [ "$CONTEXT" = "none" ]; then
  error "No kubectl context found. Configure kubeconfig first."
  exit 1
fi

success "Current context: ${CONTEXT}"

# Check cluster reachability
if kubectl cluster-info &>/dev/null 2>&1; then
  success "Cluster is reachable"
else
  error "Cannot reach cluster. Check VPN or kubeconfig."
  exit 1
fi

# Check RBAC permissions
info "Checking RBAC permissions..."
RBAC_OK=true

for resource in pods events nodes services deployments; do
  if kubectl auth can-i get "$resource" --all-namespaces &>/dev/null 2>&1; then
    success "can-i get $resource --all-namespaces ✓"
  else
    warn "No permission: get $resource --all-namespaces"
    RBAC_OK=false
  fi
done

if [ "$RBAC_OK" = false ]; then
  warn "Some RBAC permissions missing — agent may have limited functionality"
fi

# =============================================================================
# SECTION 4: Auto-Discover Prometheus
# =============================================================================
section "Auto-Discovering Prometheus"

PROMETHEUS_URL=""

info "Searching for Prometheus services across all namespaces..."

# Get candidate services
PROM_CANDIDATES=$(kubectl get svc -A -o json 2>/dev/null | jq -r '
  .items[] |
  select(
    (.metadata.name | test("prometheus"; "i")) and
    (.metadata.name | test("pushgateway|blackbox|adapter|node-exporter|kube-state"; "i") | not)
  ) |
  "\(.metadata.namespace) \(.metadata.name) \(.spec.ports[0].port)"
' 2>/dev/null || echo "")

if [ -z "$PROM_CANDIDATES" ]; then
  warn "No Prometheus services found via kubectl"
else
  echo ""
  echo "  Found these Prometheus candidates:"
  echo "  ┌─────────────────────────────────────────────────────────────┐"
  while IFS= read -r line; do
    NS=$(echo "$line" | awk '{print $1}')
    SVC=$(echo "$line" | awk '{print $2}')
    PORT=$(echo "$line" | awk '{print $3}')
    echo "  │  http://${SVC}.${NS}.svc.cluster.local:${PORT}"
    # Test connectivity
    TEST_URL="http://${SVC}.${NS}.svc.cluster.local:${PORT}"
    STATUS=$(curl -s --max-time 3 -o /dev/null -w "%{http_code}" \
      "${TEST_URL}/-/healthy" 2>/dev/null || echo "000")
    if [ "$STATUS" = "200" ]; then
      echo "  │  └─ ✅ REACHABLE"
      PROMETHEUS_URL="${TEST_URL}"
    else
      echo "  │  └─ ⚠️  Not reachable from this machine (HTTP ${STATUS})"
      echo "  │     (May still work from inside the cluster)"
      # Store it anyway as best candidate
      [ -z "$PROMETHEUS_URL" ] && PROMETHEUS_URL="${TEST_URL}"
    fi
  done <<< "$PROM_CANDIDATES"
  echo "  └─────────────────────────────────────────────────────────────┘"
fi

# If still not found, try common known patterns
if [ -z "$PROMETHEUS_URL" ]; then
  info "Trying known URL patterns..."
  KNOWN_PATTERNS=(
    "http://prometheus-operated.monitoring.svc.cluster.local:9090"
    "http://kube-prometheus-stack-prometheus.monitoring.svc.cluster.local:9090"
    "http://prometheus-server.monitoring.svc.cluster.local:80"
    "http://prometheus-operated.cattle-monitoring-system.svc.cluster.local:9090"
    "http://prometheus-k8s.openshift-monitoring.svc.cluster.local:9090"
    "http://prometheus.monitoring.svc.cluster.local:9090"
    "http://prometheus.observability.svc.cluster.local:9090"
  )
  for url in "${KNOWN_PATTERNS[@]}"; do
    STATUS=$(curl -s --max-time 2 -o /dev/null -w "%{http_code}" \
      "${url}/-/healthy" 2>/dev/null || echo "000")
    if [ "$STATUS" = "200" ]; then
      PROMETHEUS_URL="$url"
      success "Found Prometheus at: $url"
      break
    fi
  done
fi

if [ -z "$PROMETHEUS_URL" ]; then
  warn "Could not auto-discover Prometheus URL"
  warn "This is normal if running outside the cluster (no direct svc access)"
  echo ""
  read -p "  Enter Prometheus URL manually (or press Enter to skip): " MANUAL_URL
  PROMETHEUS_URL="${MANUAL_URL:-NOT_CONFIGURED}"
else
  success "Prometheus URL: ${PROMETHEUS_URL}"
  echo ""
  read -p "  Override Prometheus URL? [Press Enter to keep above, or type new URL]: " OVERRIDE
  [ -n "$OVERRIDE" ] && PROMETHEUS_URL="$OVERRIDE"
fi

# =============================================================================
# SECTION 5: Auto-Discover Alertmanager
# =============================================================================
section "Auto-Discovering Alertmanager"

ALERTMANAGER_URL=""

AM_CANDIDATES=$(kubectl get svc -A -o json 2>/dev/null | jq -r '
  .items[] |
  select(.metadata.name | test("alertmanager"; "i")) |
  "\(.metadata.namespace) \(.metadata.name) \(.spec.ports[0].port)"
' 2>/dev/null || echo "")

if [ -n "$AM_CANDIDATES" ]; then
  echo ""
  echo "  Found these Alertmanager candidates:"
  echo "  ┌─────────────────────────────────────────────────────────────┐"
  while IFS= read -r line; do
    NS=$(echo "$line" | awk '{print $1}')
    SVC=$(echo "$line" | awk '{print $2}')
    PORT=$(echo "$line" | awk '{print $3}')
    TEST_URL="http://${SVC}.${NS}.svc.cluster.local:${PORT}"
    echo "  │  ${TEST_URL}"
    STATUS=$(curl -s --max-time 3 -o /dev/null -w "%{http_code}" \
      "${TEST_URL}/-/healthy" 2>/dev/null || echo "000")
    if [ "$STATUS" = "200" ]; then
      echo "  │  └─ ✅ REACHABLE"
      ALERTMANAGER_URL="${TEST_URL}"
    else
      echo "  │  └─ ⚠️  Not reachable (HTTP ${STATUS}) — storing as candidate"
      [ -z "$ALERTMANAGER_URL" ] && ALERTMANAGER_URL="${TEST_URL}"
    fi
  done <<< "$AM_CANDIDATES"
  echo "  └─────────────────────────────────────────────────────────────┘"
fi

if [ -z "$ALERTMANAGER_URL" ]; then
  warn "Could not auto-discover Alertmanager"
  read -p "  Enter Alertmanager URL manually (or press Enter to skip): " MANUAL_AM
  ALERTMANAGER_URL="${MANUAL_AM:-NOT_CONFIGURED}"
else
  success "Alertmanager URL: ${ALERTMANAGER_URL}"
  read -p "  Override Alertmanager URL? [Press Enter to keep, or type new URL]: " OVERRIDE_AM
  [ -n "$OVERRIDE_AM" ] && ALERTMANAGER_URL="$OVERRIDE_AM"
fi

# =============================================================================
# SECTION 6: Auto-Discover Grafana
# =============================================================================
section "Auto-Discovering Grafana"

GRAFANA_URL=""

GRAFANA_SVC=$(kubectl get svc -A -o json 2>/dev/null | jq -r '
  .items[] |
  select(.metadata.name | test("grafana"; "i")) |
  "\(.metadata.namespace) \(.metadata.name) \(.spec.ports[0].port)"
' 2>/dev/null | head -1 || echo "")

if [ -n "$GRAFANA_SVC" ]; then
  NS=$(echo "$GRAFANA_SVC" | awk '{print $1}')
  SVC=$(echo "$GRAFANA_SVC" | awk '{print $2}')
  PORT=$(echo "$GRAFANA_SVC" | awk '{print $3}')
  GRAFANA_URL="http://${SVC}.${NS}.svc.cluster.local:${PORT}"
  success "Grafana found: ${GRAFANA_URL}"
  read -p "  Override Grafana URL? [Press Enter to keep, or type new URL]: " OVERRIDE_GF
  [ -n "$OVERRIDE_GF" ] && GRAFANA_URL="$OVERRIDE_GF"
else
  warn "Grafana not found via kubectl"
  read -p "  Enter Grafana URL manually (or press Enter to skip): " MANUAL_GF
  GRAFANA_URL="${MANUAL_GF:-NOT_CONFIGURED}"
fi

# =============================================================================
# SECTION 7: Auto-Discover Loki (optional)
# =============================================================================
section "Auto-Discovering Loki (Optional)"

LOKI_URL=""

LOKI_SVC=$(kubectl get svc -A -o json 2>/dev/null | jq -r '
  .items[] |
  select(
    (.metadata.name | test("loki"; "i")) and
    (.metadata.name | test("grafana"; "i") | not)
  ) |
  "\(.metadata.namespace) \(.metadata.name) \(.spec.ports[0].port)"
' 2>/dev/null | head -1 || echo "")

if [ -n "$LOKI_SVC" ]; then
  NS=$(echo "$LOKI_SVC" | awk '{print $1}')
  SVC=$(echo "$LOKI_SVC" | awk '{print $2}')
  PORT=$(echo "$LOKI_SVC" | awk '{print $3}')
  LOKI_URL="http://${SVC}.${NS}.svc.cluster.local:${PORT}"
  success "Loki found: ${LOKI_URL}"
else
  warn "Loki not found — log querying will use kubectl logs only"
  LOKI_URL="NOT_CONFIGURED"
fi

# =============================================================================
# SECTION 8: Write Config File
# =============================================================================
section "Writing Configuration"

mkdir -p "${CONFIG_DIR}"

cat > "${CONFIG_FILE}" << EOF
# k8s Debugging Agent — Environment Config
# Generated: $(date)
# Cluster:   ${CONTEXT}
# 
# This file is read by the k8s-pod-debugger agent at runtime.
# Edit this file to update URLs when switching clusters.

PROMETHEUS_URL=${PROMETHEUS_URL}
ALERTMANAGER_URL=${ALERTMANAGER_URL}
GRAFANA_URL=${GRAFANA_URL}
LOKI_URL=${LOKI_URL}
K8S_CLUSTER_CONTEXT=${CONTEXT}
EOF

success "Config written to: ${CONFIG_FILE}"
echo ""
cat "${CONFIG_FILE}"

# =============================================================================
# SECTION 9: Final Summary
# =============================================================================
section "Bootstrap Complete"

echo ""
echo "  ┌─────────────────────────────────────────────────────────────┐"
echo "  │  Discovery Summary                                          │"
echo "  ├─────────────────────────────────────────────────────────────┤"

check_status() {
  local label="$1"
  local url="$2"
  if [ "$url" = "NOT_CONFIGURED" ]; then
    printf "  │  %-20s %-35s │\n" "${label}:" "⚠️  Not configured"
  else
    printf "  │  %-20s %-35s │\n" "${label}:" "✅ ${url:0:40}"
  fi
}

check_status "Prometheus"    "$PROMETHEUS_URL"
check_status "Alertmanager"  "$ALERTMANAGER_URL"
check_status "Grafana"       "$GRAFANA_URL"
check_status "Loki"          "$LOKI_URL"

echo "  └─────────────────────────────────────────────────────────────┘"
echo ""
echo -e "${CYAN}  Next Steps:${NC}"
echo ""
echo "  1. Push your repo to GitHub:"
echo "     git add . && git commit -m 'init' && git push"
echo ""
echo "  2. Open Claude Code in this directory:"
echo "     claude"
echo ""
echo "  3. Install the plugin (or accept auto-suggestion):"
echo "     /plugin marketplace add annova12/k8s-debugging-agent"
echo "     /plugin install k8s-tools"
echo ""
echo "  4. Ask the agent:"
echo "     'Debug pod <name> in namespace <ns>'"
echo "     'Why is pod <name> crashlooping?'"
echo "     'Check all failing pods in namespace <ns>'"
echo ""

if [ "$PROMETHEUS_URL" = "NOT_CONFIGURED" ]; then
  echo -e "  ${YELLOW}NOTE:${NC} Prometheus not configured."
  echo "  Agent will use kubectl-only mode for this cluster."
  echo "  Re-run bootstrap.sh after setting up Prometheus."
  echo ""
fi

success "Bootstrap done! Config saved at: ${CONFIG_FILE}"