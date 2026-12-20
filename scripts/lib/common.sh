# Shared helpers for hermes-reviewer scripts and tests (ported from the spike 05 lib.sh).
# Usage (first lines of every script):
#   HR_NAME=check-cluster; source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
# Results: out/<HR_NAME>-results.txt (PASS/FAIL/INFO/STOP lines, fresh per run); details: out/<HR_NAME>-details.log.
# RESULTS / DETAILS can be preset by the caller.
HR_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HR_NAME="${HR_NAME:-$(basename "${0%.sh}")}"
OUT_DIR="$HR_ROOT/out"
mkdir -p "$OUT_DIR/facts"
RESULTS="${RESULTS:-$OUT_DIR/$HR_NAME-results.txt}"
DETAILS="${DETAILS:-$OUT_DIR/$HR_NAME-details.log}"
: >"$RESULTS"; : >"$DETAILS"
HR_LABEL="${HR_LABEL:-hermes-reviewer}"
HR_CACHE="${HR_CACHE:-$HOME/.cache/hermes-reviewer}"
HR_CONTEXT="${HR_CONTEXT:-kind-hermes}"
HR_NODE="${HR_NODE:-hermes-control-plane}"
export GIT_TERMINAL_PROMPT=0

start_log() { exec > >(tee -a "$OUT_DIR/$1.log") 2>&1; echo "=== $1 $(date -Is)"; }
step() { echo; echo "--- $*"; echo "--- $* ($(date +%T))" >>"$DETAILS"; }
_rec() { echo "$1: $2" | tee -a "$RESULTS"; }
info() { echo "INFO: $1: $2" | tee -a "$RESULTS"; }
stop() { echo "STOP: $1" | tee -a "$RESULTS"; summary; exit 1; }

# check NAME CMD... : runs CMD, output to the details log, PASS/FAIL line in the results file
# (CMD and its arguments are written to the details log: never pass a secret as an argument; use a function.)
check() {
  local n="$1"; shift
  echo "> $n :: $*" >>"$DETAILS"
  if "$@" >>"$DETAILS" 2>&1; then _rec PASS "$n"; return 0; else _rec FAIL "$n"; return 1; fi
}
# verdict NAME STATUS : PASS when STATUS is 0 (for results computed earlier in the script)
verdict() { if [[ $2 == 0 ]]; then _rec PASS "$1"; else _rec FAIL "$1"; fi; [[ $2 == 0 ]]; }

# wait_for TIMEOUT_S INTERVAL_S CMD... : retry CMD until it succeeds or the timeout passes. Sets WAITED (seconds).
# CMD may be a shell function; every kubectl/curl inside the helpers carries its own `timeout`.
wait_for() {
  local to="$1" iv="$2" t0=$SECONDS; shift 2
  while :; do
    if "$@" >>"$DETAILS" 2>&1; then WAITED=$((SECONDS - t0)); return 0; fi
    (( SECONDS - t0 >= to )) && { WAITED=$((SECONDS - t0)); return 1; }
    sleep "$iv"
  done
}

# retry N DELAY_S CMD... : run CMD up to N times, doubling the delay (max 60 s). Output to the details log.
retry() {
  local n="$1" d="$2" i; shift 2
  for ((i = 1; i <= n; i++)); do
    "$@" >>"$DETAILS" 2>&1 && return 0
    echo "  attempt $i/$n failed: $*" >>"$DETAILS"
    (( i < n )) && sleep "$d"; d=$(( d * 2 > 60 ? 60 : d * 2 ))
  done
  return 1
}

# Stage gate: stage N TITLE ... end_stage -> STOP at the first stage that recorded a FAIL (later stages would be void).
STAGE=""; STAGE_F0=0; STAGE_T0=0
_fails() { local c; c=$(grep -c '^FAIL' "$RESULTS" 2>/dev/null); echo "${c:-0}"; }
stage() { STAGE="$1"; shift; step "[$STAGE] $*"; STAGE_F0=$(_fails); STAGE_T0=$SECONDS; }
end_stage() {
  local f=$(( $(_fails) - STAGE_F0 ))
  info "[$STAGE] stage done" "$f FAIL, $((SECONDS - STAGE_T0)) s"
  (( f == 0 )) || stop "stage $STAGE had $f FAIL line(s); later stages would be void (see out/$HR_NAME-details.log)."
}

# hr_up: bring the kind node, the local registry and the model relay back, then wait <=180 s for the API
# (/readyz), CoreDNS Ready and the kubernetes.default Service answering through the API
# (spike lesson: DNS/Service lag after a WSL restart). Returns 1 on timeout.
_hr_kc() { timeout 15 kubectl --context "$HR_CONTEXT" "$@"; }
_hr_ready() {
  _hr_kc get --raw /readyz >/dev/null || return 1
  [[ "$(_hr_kc -n kube-system get pods -l k8s-app=kube-dns \
        -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c True)" -ge 1 ]] || return 1
  _hr_kc -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns \
    -o jsonpath='{.items[*].endpoints[*].addresses[*]}' | grep -q . || return 1
  _hr_kc get --raw /api/v1/namespaces/default/services/kubernetes >/dev/null
}
hr_up() {
  docker start "$HR_NODE" kind-registry >/dev/null 2>&1 || true
  systemctl start hermes-ollama-relay >/dev/null 2>&1 || true
  if wait_for 180 5 _hr_ready; then info "hr_up" "cluster ready after ${WAITED}s"; return 0; fi
  info "hr_up" "cluster not ready after ${WAITED}s"; return 1
}

summary() {
  local p f s
  p=$(grep -c '^PASS' "$RESULTS" 2>/dev/null); f=$(grep -c '^FAIL' "$RESULTS" 2>/dev/null); s=$(grep -c '^STOP' "$RESULTS" 2>/dev/null)
  echo "SUMMARY: $HR_LABEL $HR_NAME finished $(date -Is): ${p:-0} PASS, ${f:-0} FAIL, ${s:-0} STOP, ${SECONDS}s total." | tee -a "$RESULTS"
}
