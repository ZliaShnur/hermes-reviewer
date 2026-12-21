#!/usr/bin/env bash
# check-lifecycle.sh - documented lifecycle: scripts/restart-hermes.sh (Sandbox recreate keeps the PVC and the run journal)
# and scripts/teardown.sh --dry-run (lists every destructive action, executes none).
# Results: out/check-lifecycle-results.txt (PASS/FAIL/INFO/STOP), details out/check-lifecycle-details.log.
# Restart output: out/check-lifecycle-restart.txt; dry-run output: out/check-lifecycle-teardown.txt.
# Never runs teardown.sh without --dry-run. Never reads or prints a Secret.
set -u
HR_NAME=check-lifecycle
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 2
RST="$OUT_DIR/check-lifecycle-restart.txt"; TDN="$OUT_DIR/check-lifecycle-teardown.txt"
k() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }

step "cluster"
check "hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (run scripts/bootstrap.sh)"

step "restart-hermes.sh"
if [[ -f scripts/restart-hermes.sh ]]; then
  timeout 600 bash scripts/restart-hermes.sh >"$RST" 2>&1; rrc=$?
else
  echo "scripts/restart-hermes.sh missing" >"$RST"; rrc=127
fi
{ echo "> restart-hermes.sh rc=$rrc"; cat "$RST"; } >>"$DETAILS"
info "restart-hermes.sh" "rc=$rrc, $(grep -c '^PASS' "$RST") PASS, $(grep -cE '^(FAIL|STOP)' "$RST") FAIL/STOP (out/check-lifecycle-restart.txt)"
for want in "Sandbox recreated, same PVC UID" "list_runs still lists"; do
  line="$(grep -m1 "^PASS: $want" "$RST")"
  if [[ -n $line ]]; then _rec PASS "${line#PASS: }"; else _rec FAIL "$want (not in restart-hermes.sh output)"; fi
done

step "teardown.sh --dry-run"
if [[ -f scripts/teardown.sh ]]; then
  timeout 60 bash scripts/teardown.sh --dry-run >"$TDN" 2>&1; trc=$?
else
  echo "scripts/teardown.sh missing" >"$TDN"; trc=127
fi
{ echo "> teardown.sh --dry-run rc=$trc"; cat "$TDN"; } >>"$DETAILS"
would_ok() {
  local n; n=$(grep -c '^WOULD:' "$TDN")
  echo "WOULD lines: $n, rc=$trc"
  [[ $trc == 0 && $n == 3 ]] || return 1
  grep '^WOULD:' "$TDN" | grep -q 'kind delete cluster --name hermes' || return 1
  grep '^WOULD:' "$TDN" | grep -q 'docker rm -f kind-registry' || return 1
  grep '^WOULD:' "$TDN" | grep 'systemctl' | grep -q 'hermes-ollama-relay'
}
check "teardown dry-run lists cluster, registry, relay" would_ok

untouched() {
  timeout 30 kind get clusters | grep -qx hermes || { echo "kind cluster hermes not listed"; return 1; }
  [[ "$(timeout 15 docker inspect -f '{{.State.Running}}' "$HR_NODE")" == true ]] || { echo "node container not running"; return 1; }
  [[ "$(k get --raw /readyz)" == ok ]] || { echo "/readyz not ok"; return 1; }
}
check "cluster untouched by dry-run" untouched
summary
