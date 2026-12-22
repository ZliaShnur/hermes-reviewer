#!/usr/bin/env bash
# check-network.sh - NetworkPolicy checks (plan Task 9, design 7.9). Results: out/check-network-results.txt (fresh per run).
# Every probe is a TCP connect from inside a pod (python socket, 5 s timeout, DNS resolved first and printed in the
# details log). "blocked" means the connect TIMED OUT (policy drop); "refused" or "connected" is a FAIL.
# Unlisted-port probes go to the pod IP (a ClusterIP without that port would time out even with no policy).
# S5 (T6 review): Hermes A2A ingress (9900) must be closed to every pod except the kagent relay/controller,
# checked from pr-bridge (review) and from a throwaway probe pod in `default` (no policies there).
# No token is read here; no Secret is read or printed.
#   bash scripts/check-network.sh [--no-hr-up]
set -u
export PYTHONDONTWRITEBYTECODE=1 GIT_TERMINAL_PROMPT=0
HR_NAME=check-network; source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/incluster.sh"
cd "$HR_ROOT" || exit 2

NP_T=5
NP_PROBE_POD="${NP_PROBE_POD:-hr-np-probe}"
DENY_NS=(hermes-review review llm-gateway kagent)

# Runs in a pod: argv HOST PORT TIMEOUT -> "RESULT <connected|timeout|refused|error:N|dnsfail> <ip>"
_NP_PY='
import socket, sys
h, p, t = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
try:
    ip = socket.getaddrinfo(h, p, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
except Exception as e:
    print("RESULT dnsfail -", type(e).__name__); sys.exit(0)
s = socket.socket(); s.settimeout(t)
try:
    s.connect((ip, p)); r = "connected"
except socket.timeout: r = "timeout"
except ConnectionRefusedError: r = "refused"
except OSError as e: r = "error:%s" % e.errno
finally: s.close()
print("RESULT", r, ip)
'

# probe FROM HOST PORT -> sets NP_R (result word) and NP_IP
probe() {
  local from="$1" host="$2" port="$3" out
  case "$from" in
    hermes) out="$(IC_T=30 hermes_py "$_NP_PY" "$host" "$port" "$NP_T" 2>&1)" ;;
    bridge) out="$(timeout 30 kubectl --context "$HR_CONTEXT" -n "$IC_BRIDGE_NS" exec deploy/pr-bridge -c bridge -- \
                   python -c "$_NP_PY" "$host" "$port" "$NP_T" 2>&1)" ;;
    *) out="RESULT error:from -" ;;
  esac
  echo "> probe $from -> $host:$port :: $out" >>"$DETAILS"
  read -r _ NP_R NP_IP _ <<<"$(grep '^RESULT' <<<"$out" | tail -1)"
  NP_R="${NP_R:-error:noresult}"; NP_IP="${NP_IP:--}"
}
expect_open() { # NAME FROM HOST PORT
  probe "$2" "$3" "$4"
  if [[ $NP_R == connected ]]; then _rec PASS "allowed: $1"; else _rec FAIL "allowed: $1 ($NP_R, resolved $NP_IP)"; fi
}
expect_blocked() { # LINE FROM HOST PORT  (LINE may contain {ip})
  probe "$2" "$3" "$4"
  local l="${1//\{ip\}/$NP_IP}"
  if [[ $NP_R == timeout ]]; then _rec PASS "blocked: $l"; else _rec FAIL "blocked: $l (got $NP_R, resolved $NP_IP)"; fi
}

_kc() { timeout 20 kubectl --context "$HR_CONTEXT" "$@"; }

step "cluster"
if [[ "${1:-}" != --no-hr-up ]]; then hr_up || stop "hr_up failed (see out/check-network-details.log)"; fi
HERMES_IP="$(_kc -n "$IC_HERMES_NS" get pod "$IC_HERMES_POD" -o jsonpath='{.status.podIP}' 2>>"$DETAILS")"
BRIDGE_IP="$(_kc -n "$IC_BRIDGE_NS" get pods -l app=pr-bridge -o jsonpath='{.items[0].status.podIP}' 2>>"$DETAILS")"
[[ -n $HERMES_IP && -n $BRIDGE_IP ]] || stop "pod IPs not found (hermes '$HERMES_IP', pr-bridge '$BRIDGE_IP')"
if _kc -n "$IC_HERMES_NS" get svc "$IC_HERMES_POD" >/dev/null 2>&1; then A2A_HOST="$IC_HERMES_POD.$IC_HERMES_NS.svc.cluster.local"
else A2A_HOST="$HERMES_IP"; fi
info "targets" "hermes $HERMES_IP, pr-bridge $BRIDGE_IP, a2a target $A2A_HOST:9900"

step "egress from Hermes"
expect_open "hermes -> litellm.llm-gateway:4000" hermes litellm.llm-gateway.svc.cluster.local 4000
expect_open "hermes -> pr-bridge.review:8080" hermes pr-bridge.review.svc.cluster.local 8080
probe hermes api.github.com 443
if [[ $NP_R == timeout ]]; then _rec PASS "blocked: hermes -> api.github.com:443 (resolved $NP_IP, connect timed out)"
else _rec FAIL "blocked: hermes -> api.github.com:443 (got $NP_R, resolved $NP_IP)"; fi
expect_blocked "hermes -> kubernetes.default.svc:443" hermes kubernetes.default.svc.cluster.local 443
expect_blocked "hermes -> pr-bridge.review:9999 (unlisted port)" hermes "$BRIDGE_IP" 9999

step "S5: Hermes A2A ingress only from kagent"
expect_blocked "pr-bridge.review -> hermes-r.hermes-review:9900" bridge "$A2A_HOST" 9900
_kc -n default delete pod "$NP_PROBE_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
IMG="$(_kc -n "$IC_BRIDGE_NS" get deploy pr-bridge -o jsonpath='{.spec.template.spec.containers[?(@.name=="bridge")].image}')"
po=""
if [[ -n $IMG ]] && _kc -n default run "$NP_PROBE_POD" --image="$IMG" --image-pull-policy=Never --restart=Never \
     --labels=app.kubernetes.io/part-of=hermes-reviewer --command -- python -c "$_NP_PY" "$A2A_HOST" 9900 "$NP_T" >>"$DETAILS" 2>&1; then
  timeout 70 kubectl --context "$HR_CONTEXT" -n default wait "pod/$NP_PROBE_POD" \
    --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s >>"$DETAILS" 2>&1
  po="$(_kc -n default logs "$NP_PROBE_POD" 2>&1)"
fi
_kc -n default delete pod "$NP_PROBE_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
echo "> probe default/$NP_PROBE_POD -> $A2A_HOST:9900 :: $po" >>"$DETAILS"
read -r _ NP_R NP_IP _ <<<"$(grep '^RESULT' <<<"$po" | tail -1)"
if [[ ${NP_R:-} == timeout ]]; then _rec PASS "blocked: probe pod (default) -> hermes-r.hermes-review:9900"
else _rec FAIL "blocked: probe pod (default) -> hermes-r.hermes-review:9900 (got ${NP_R:-no result}, image ${IMG:-none})"; fi

step "entry policy: only the entry Envoy pods reach kagent :8083/:8080"
# G2-fix-A: a throwaway pod in envoy-gateway-system WITHOUT the Envoy owning-gateway labels must time out on the
# kagent controller (8083) and UI (8080) pod IPs; the entry route itself is covered by check-entry.sh. Pod deleted after.
NP_ENTRY_POD="${NP_ENTRY_POD:-hr-np-entry-probe}"
for t in "controller 8083" "ui 8080"; do
  read -r comp port <<<"$t"
  tip="$(_kc -n kagent get pods -l app.kubernetes.io/name=kagent,app.kubernetes.io/instance=kagent,app.kubernetes.io/component=$comp \
        -o jsonpath='{.items[0].status.podIP}' 2>>"$DETAILS")"
  po=""
  _kc -n envoy-gateway-system delete pod "$NP_ENTRY_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
  if [[ -n $tip && -n ${IMG:-} ]] && _kc -n envoy-gateway-system run "$NP_ENTRY_POD" --image="$IMG" --image-pull-policy=Never \
       --restart=Never --labels=app.kubernetes.io/part-of=hermes-reviewer --command -- python -c "$_NP_PY" "$tip" "$port" "$NP_T" >>"$DETAILS" 2>&1; then
    timeout 70 kubectl --context "$HR_CONTEXT" -n envoy-gateway-system wait "pod/$NP_ENTRY_POD" \
      --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s >>"$DETAILS" 2>&1
    po="$(_kc -n envoy-gateway-system logs "$NP_ENTRY_POD" 2>&1)"
  fi
  _kc -n envoy-gateway-system delete pod "$NP_ENTRY_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
  echo "> probe envoy-gateway-system/$NP_ENTRY_POD (no Envoy labels) -> kagent $comp $tip:$port :: $po" >>"$DETAILS"
  read -r _ NP_R NP_IP _ <<<"$(grep '^RESULT' <<<"$po" | tail -1)"
  if [[ ${NP_R:-} == timeout ]]; then _rec PASS "blocked: unlabelled pod (envoy-gateway-system) -> kagent $comp :$port"
  else _rec FAIL "blocked: unlabelled pod (envoy-gateway-system) -> kagent $comp :$port (got ${NP_R:-no result}, target ${tip:-none})"; fi
done

step "default deny"
missing=()
for ns in "${DENY_NS[@]}"; do
  _kc -n "$ns" get networkpolicies -o json 2>>"$DETAILS" | jq -e '[.items[] | select(
      ((.spec.podSelector // {}) | length) == 0
      and ((.spec.policyTypes // []) | index("Ingress")) and ((.spec.policyTypes // []) | index("Egress"))
      and ((.spec.ingress // []) | length) == 0 and ((.spec.egress // []) | length) == 0)] | length > 0' >>"$DETAILS" 2>&1 \
    || missing+=("$ns")
done
DENY_LIST="$(IFS=,; echo "${DENY_NS[*]}")"; DENY_LIST="${DENY_LIST//,/, }"
if (( ${#missing[@]} == 0 )); then _rec PASS "default-deny present in $DENY_LIST"
else _rec FAIL "default-deny present in $DENY_LIST (missing: ${missing[*]})"; fi

summary
[[ $(_fails) == 0 ]]
