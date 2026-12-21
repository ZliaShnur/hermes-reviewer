#!/usr/bin/env bash
# restart-hermes.sh - documented Hermes restart (Q44, replaces the A1 roller): delete the Sandbox hermes-review/hermes-r,
# let Flux (Kustomization app-hermes) recreate it, and prove the PVC "data" (whenDeleted: Retain) and its run journal survive.
# Prints: PASS: Sandbox recreated, same PVC UID <uid>   and   PASS: list_runs still lists <n> runs
# Results: out/restart-hermes-results.txt, details out/restart-hermes-details.log. Never reads or prints a Secret.
# The run count is what the plugin's list_runs counts (every readable journal record), read in-container, no model call.
set -u
HR_NAME=restart-hermes
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$HR_ROOT/scripts/lib/incluster.sh"
cd "$HR_ROOT" || exit 2
FS=flux-system; HNS=hermes-review; SBX=hermes-r; HPOD=hermes-r
k() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }

# Runs in hermes-r: mirrors core.Journal.all() (the records list_runs returns); prints the count.
_RUNS_PY='
import glob, json, os
d = os.environ.get("PR_REVIEW_JOURNAL_DIR", "/opt/data/pr-review/journal")
n = 0
for p in glob.glob(os.path.join(d, "*.json")):
    try:
        with open(p, encoding="utf-8") as f: json.load(f)
        n += 1
    except (OSError, ValueError):
        pass
print(n)
'
run_count() { IC_T=40 hermes_py "$_RUNS_PY" </dev/null 2>>"$DETAILS" | tail -1 | tr -dc '0-9'; }
pvc_name() { k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}' 2>/dev/null; }
pvc_uid() { local c; c="$(pvc_name)"; [[ -n $c ]] && k -n "$HNS" get pvc "$c" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
sbx_uid() { k -n "$HNS" get sandboxes.agents.x-k8s.io "$SBX" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
pod_uid() { k -n "$HNS" get pod "$HPOD" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
sbx_gone() { ! k -n "$HNS" get sandboxes.agents.x-k8s.io "$SBX" >/dev/null 2>&1; }
pod_gone() { local u; u="$(pod_uid)"; [[ -z $u || $u != "$POD0" ]]; }
new_ready() {
  local su r cr pu
  su="$(sbx_uid)"; pu="$(pod_uid)"
  r="$(k -n "$HNS" get sandboxes.agents.x-k8s.io "$SBX" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  cr="$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.status.containerStatuses[?(@.name=="hermes")].ready}' 2>/dev/null)"
  echo "sandbox uid=${su:-none} Ready=${r:-none} pod uid=${pu:-none} hermes ready=${cr:-none}"
  [[ -n $su && $su != "$SBX0" && $r == True && -n $pu && $pu != "$POD0" && $cr == true ]]
}
reconcile() {
  if command -v flux >/dev/null 2>&1; then
    timeout 180 flux --context "$HR_CONTEXT" reconcile ks app-hermes --with-source && return 0
    echo "flux reconcile failed: annotate instead"
  fi
  local ts; ts="$(date +%s)"
  k -n "$FS" annotate --overwrite gitrepositories.source.toolkit.fluxcd.io flux-system "reconcile.fluxcd.io/requestedAt=$ts" &&
    k -n "$FS" annotate --overwrite kustomizations.kustomize.toolkit.fluxcd.io app-hermes "reconcile.fluxcd.io/requestedAt=$ts"
}

step "cluster"
check "hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (run scripts/bootstrap.sh)"

step "before"
SBX0="$(sbx_uid)"; POD0="$(pod_uid)"; PVCN="$(pvc_name)"; PVC0="$(pvc_uid)"; N0="$(run_count)"
info "before" "sandbox uid ${SBX0:-none}, pod uid ${POD0:-none}, PVC ${PVCN:-none} uid ${PVC0:-none}, runs ${N0:-unknown}"
[[ -n $SBX0 && -n $PVC0 ]] || stop "Sandbox $HNS/$SBX or its data PVC not found"

step "delete Sandbox $HNS/$SBX"
check "Sandbox $HNS/$SBX deleted" timeout 200 kubectl --context "$HR_CONTEXT" -n "$HNS" delete sandboxes.agents.x-k8s.io "$SBX" --wait=true --timeout=180s
wait_for 120 3 pod_gone; info "old pod gone" "after ${WAITED}s"

step "Flux recreates it"
check "Flux asked to reconcile app-hermes" reconcile
if wait_for 300 10 new_ready; then info "Sandbox and container hermes Ready" "after ${WAITED}s"
else _rec FAIL "Sandbox recreated and container hermes Ready within 300 s"; fi

step "after"
PVC1="$(pvc_uid)"
info "after" "sandbox uid $(sbx_uid), pod uid $(pod_uid), PVC $(pvc_name) uid ${PVC1:-none}"
verdict "Sandbox recreated, same PVC UID ${PVC1:-none}" "$([[ -n $PVC1 && $PVC1 == "$PVC0" && $(sbx_uid) != "$SBX0" ]] && echo 0 || echo 1)"
cnt_ok() { N1="$(run_count)"; echo "runs now: ${N1:-unknown}"; [[ -n $N1 && -n $N0 && $N1 -ge $N0 ]]; }
N1=""; wait_for 60 5 cnt_ok
verdict "list_runs still lists ${N1:-unknown} runs (before: ${N0:-unknown})" "$([[ -n $N1 && -n $N0 && $N1 -ge $N0 ]] && echo 0 || echo 1)"
summary
