#!/usr/bin/env bash
# check-apps.sh - Flux stage apps: LiteLLM gateway, Hermes Sandbox hermes-r (pr-review plugin), kagent BYO Agent
# hermes-review and pr-bridge (ported from spike 05 run.sh stages 0-4).
# Results: out/check-apps-results.txt (PASS/FAIL/INFO/STOP), details out/check-apps-details.log.
# Never reads or prints a Secret: in-pod helpers (scripts/lib/incluster.sh) read every token inside the pod.
# The caller warms the model first (the first Hermes turn on a fresh pod takes 150-185 s).
set -u
HR_NAME=check-apps
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
source "$HR_ROOT/scripts/lib/incluster.sh"
cd "$HR_ROOT" || exit 2
FACTS="$OUT_DIR/facts/check-apps"; mkdir -p "$FACTS"

FS=flux-system; LNS=llm-gateway; HNS=hermes-review; BNS=review; KNS=kagent
APPS=(app-llm-gateway app-hermes app-kagent-agents app-review)
REPO_WANT="${HR_REPO:-ZliaShnur/hermes-reviewer}"
k() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }
code_of() { tail -1 "$1" | awk '{print $2}'; }
body_of() { sed '$d' "$1"; }

step "cluster"
check "hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (run scripts/bootstrap.sh)"
# The app Kustomizations present at all? Without them every wait below is a single attempt (fast FAIL list).
if k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io app-review >/dev/null 2>&1; then W=900; else W=1; fi
info "apps" "Kustomization app-review present: $([[ $W == 1 ]] && echo no || echo yes)"

step "Kustomizations"
ks_apps_ok() {
  local a s rc=0
  for a in "${APPS[@]}"; do
    s="$(k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io "$a" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
    echo "$a Ready=${s:-missing}"; [[ $s == True ]] || rc=1
  done
  return $rc
}
check "Kustomizations app-llm-gateway, app-hermes, app-kagent-agents, app-review Ready" wait_for "$W" 15 ks_apps_ok

step "LiteLLM ($LNS)"
_LLM_GET_PY='
import sys, os, urllib.request, urllib.error
u, auth = sys.argv[1], sys.argv[2] == "1"
h = {"Authorization": "Bearer " + os.environ["LITELLM_API_KEY"]} if auth else {}
try:
    with urllib.request.urlopen(urllib.request.Request(u, headers=h), timeout=20) as x: c, b = x.status, x.read()
except urllib.error.HTTPError as e: c, b = e.code, e.read()
except Exception as e: c, b = 0, str(e).encode()
sys.stdout.write(b.decode("utf-8", "replace") + "\nHTTP %d\n" % c)
'
models_ok() {
  hermes_py "$_LLM_GET_PY" "$IC_LITELLM_URL/v1/models" 1 >"$FACTS/llm-models.txt" 2>&1
  tail -1 "$FACTS/llm-models.txt"
  body_of "$FACTS/llm-models.txt" | jq -e '.data[] | select(.id=="reviewer")' >/dev/null 2>&1
}
check "LiteLLM /v1/models lists reviewer" wait_for "$(( W > 1 ? 120 : 1 ))" 5 models_ok
nokey_401() { hermes_py "$_LLM_GET_PY" "$IC_LITELLM_URL/v1/models" 0 >"$FACTS/llm-nokey.txt" 2>&1; code_of "$FACTS/llm-nokey.txt"; [[ $(code_of "$FACTS/llm-nokey.txt") == 401 ]]; }
check "LiteLLM without key -> 401" nokey_401
chat_ok() {
  llm_chat "Reply with one word: ready" >"$FACTS/llm-chat.txt" 2>&1
  tail -1 "$FACTS/llm-chat.txt"
  [[ -n "$(body_of "$FACTS/llm-chat.txt" | jq -r '.choices[0].message.content // empty' 2>/dev/null | tr -d '[:space:]')" ]]
}
check "LiteLLM chat via alias reviewer returns text" chat_ok
lu="$(k -n "$LNS" exec deploy/litellm -c litellm -- id -u 2>/dev/null)"
info "LiteLLM uid" "${lu:-unknown} (runAsNonRoot only if non-zero; open item 12)"

step "Hermes Sandbox ($HNS/hermes-r)"
sandbox_ok() {
  local r rc ac
  r="$(k -n "$HNS" get sandboxes.agents.x-k8s.io hermes-r -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  rc="$(k -n "$HNS" get pod hermes-r -o jsonpath='{.spec.runtimeClassName}' 2>/dev/null)"
  ac="$(k -n "$HNS" get pod hermes-r -o jsonpath='{.spec.automountServiceAccountToken}' 2>/dev/null)"
  echo "sandbox Ready=${r:-missing} runtimeClass=${rc:-none} automount=${ac:-unset}"
  [[ $r == True && $rc == gvisor && $ac == false ]] || return 1
  hermes_py 'import os,sys; u=os.getuid(); t=os.path.exists("/var/run/secrets/kubernetes.io/serviceaccount/token"); print("uid", u, "sa_token", t); sys.exit(0 if u == 10000 and not t else 1)'
}
check "Sandbox hermes-r Ready under gVisor, uid 10000, no SA token mounted" wait_for "$(( W > 1 ? 600 : 1 ))" 10 sandbox_ok
pvc_ok() {
  local c ph wd
  c="$(k -n "$HNS" get pod hermes-r -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}' 2>/dev/null)"
  [[ -n $c ]] || { echo "no data PVC on pod hermes-r"; return 1; }
  ph="$(k -n "$HNS" get pvc "$c" -o jsonpath='{.status.phase}')"
  wd="$(k -n "$HNS" get sandboxes.agents.x-k8s.io hermes-r -o jsonpath='{.spec.persistentVolumeClaimRetentionPolicy.whenDeleted}')"
  echo "pvc=$c phase=$ph whenDeleted=$wd"; [[ $ph == Bound && $wd == Retain ]]
}
check "PVC data bound and whenDeleted Retain" pvc_ok
health_ok() {
  hermes_py 'import urllib.request; print(urllib.request.urlopen("http://hermes-r.hermes-review.svc.cluster.local:8642/health", timeout=10).status)' | grep -qx 200
}
check "Hermes /health 200" wait_for "$(( W > 1 ? 300 : 1 ))" 5 health_ok
loaded_ok() {
  hermes_py 'import json,sys; d=json.load(open("/opt/data/pr-review/loaded.json")); print(sorted(d.get("tools", []))); sys.exit(0 if len(d.get("tools", [])) == 4 else 1)'
}
check "plugin loaded: loaded.json lists 4 tools" wait_for "$(( W > 1 ? 120 : 1 ))" 5 loaded_ok
k -n "$HNS" exec hermes-r -c hermes -- cat /opt/data/pr-review/installed-hash >"$FACTS/installed-hash.txt" 2>&1
info "plugin installed-hash" "$(tr '\n' ' ' <"$FACTS/installed-hash.txt" | cut -c1-200)"
cm_literal_ok() { k -n "$HNS" get configmap hermes-review-config -o jsonpath='{.data.config\.yaml}' | grep -qF 'api_key: ${LITELLM_API_KEY}'; }
check 'live ConfigMap hermes-review-config still contains the literal ${LITELLM_API_KEY}' cm_literal_ok

step "pr-bridge ($BNS)"
bridge_ok() {
  local repo lab pre
  timeout 70 kubectl --context "$HR_CONTEXT" -n "$BNS" rollout status deploy/pr-bridge --timeout=60s || return 1
  repo="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv GITHUB_REPO)"
  lab="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv SKIP_LABEL)" || lab=""
  pre="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv HEAD_PREFIX)" || pre=""
  echo "GITHUB_REPO=$repo SKIP_LABEL=$lab HEAD_PREFIX=${pre:-<unset>}"
  [[ $repo == "$REPO_WANT" && $lab == no-check && -z $pre ]]
}
check "pr-bridge Ready, GITHUB_REPO=$REPO_WANT, SKIP_LABEL=no-check, HEAD_PREFIX unset" wait_for "$(( W > 1 ? 180 : 1 ))" 5 bridge_ok
IC_NOAUTH=1 bridge_call POST /collect '{"pr": 1}' >"$FACTS/bridge-collect-noauth.txt" 2>&1
check "/collect without token -> 401" test "$(code_of "$FACTS/bridge-collect-noauth.txt")" = 401
# Rejected before any GitHub call (bridge.publish checks the event first); PR 1 exists, the SHA is a dummy.
bridge_call POST /publish '{"pr": 1, "commit_id": "0000000000000000000000000000000000000000", "event": "APPROVE", "summary": "check-apps COMMENT-only check", "findings": []}' \
  >"$FACTS/bridge-approve.txt" 2>&1
approve_ok() { [[ $(code_of "$FACTS/bridge-approve.txt") == 422 ]] && body_of "$FACTS/bridge-approve.txt" | jq -e '.github_calls == 0' >/dev/null; }
check "/publish event APPROVE -> 422, github_calls 0" approve_ok

step "Agent ($KNS/hermes-review)"
agent_ok() {
  local a r
  a="$(k -n "$KNS" get agents.kagent.dev hermes-review -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null)"
  r="$(k -n "$KNS" get agents.kagent.dev hermes-review -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  echo "Accepted=${a:-missing} Ready=${r:-missing}"; [[ $a == True && $r == True ]]
}
check "Agent kagent/hermes-review Accepted+Ready" wait_for "$(( W > 1 ? 300 : 1 ))" 5 agent_ok
t0=$SECONDS
if k -n "$BNS" get deploy pr-bridge >/dev/null 2>&1; then kagent_rpc 900 "Reply with one word: ready" "$FACTS/smoke.txt"; else echo "no pr-bridge" >"$FACTS/smoke.txt"; fi
R_SMOKE="$(reply_of "$FACTS/smoke.txt" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
info "smoke via kagent: seconds / HTTP / reply" "$((SECONDS - t0)) / $(tail -1 "$FACTS/smoke.txt") / $(echo "$R_SMOKE" | cut -c1-200)"
check "smoke A2A call through kagent returns text from Hermes" bash -c '[[ $2 == 200 && -n ${1//[[:space:]]/} && $1 != hermes-relay:* ]]' _ "$R_SMOKE" "$(code_of "$FACTS/smoke.txt")"
audit_n="$(k -n "$HNS" exec hermes-r -c hermes -- sh -c 'grep -c kagent-relay /opt/data/a2a_audit.jsonl' 2>/dev/null | tr -dc 0-9)"
check "a2a_audit.jsonl names peer kagent-relay" test "${audit_n:-0}" -ge 1

step "images"
bad_pods() {
  k get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.status.initContainerStatuses[*].state.waiting.reason}{" "}{.status.containerStatuses[*].state.waiting.reason}{"\n"}{end}' |
    grep -E 'ImagePullBackOff|ErrImagePull|ErrImageNeverPull' || true
}
no_bad_pods() { local b; b="$(bad_pods)"; echo "${b:-none}"; [[ -z $b ]]; }
check "no pod in ImagePullBackOff/ErrImageNeverPull" no_bad_pods
pulling="$(k get events -A --field-selector reason=Pulling -o jsonpath='{range .items[*]}{.involvedObject.namespace}/{.involvedObject.name}: {.message}{"\n"}{end}' 2>/dev/null | sort -u | head -10 | tr '\n' ';')"
info "Pulling events" "${pulling:-none}"
for ns in "$LNS" "$HNS" "$BNS" "$KNS"; do
  info "images in $ns" "$(k -n "$ns" get pods -o jsonpath='{range .items[*]}{.spec.initContainers[*].image} {.spec.containers[*].image} {end}' 2>/dev/null | tr -s ' ' | cut -c1-300)"
done
summary
