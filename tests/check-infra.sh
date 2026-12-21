#!/usr/bin/env bash
# check-infra.sh - Flux stage infra: agent-sandbox v1.0.15 (vendored manifest) and kagent 0.10.7 (HelmRelease from local-charts).
# Results: out/check-infra-results.txt (PASS/FAIL/INFO/STOP), details out/check-infra-details.log.
# Writes out/facts-ui.txt (kagent UI Service name and port). Never reads or prints a Secret.
set -u
HR_NAME=check-infra
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 2

FS=flux-system
AS=agent-sandbox-system
KA=kagent
LOCK=bootstrap/images.lock
SANDBOX_IMG=registry.k8s.io/agent-sandbox/agent-sandbox-controller:v1.0.15

k() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }
cond_ready() { # KIND NS NAME -> 0 when condition Ready is True
  [[ "$(k -n "$2" get "$1" "$3" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]
}
locked_ref() { grep -v '^#' "$LOCK" | awk '{print $1}' | grep -qxF "$1"; }

step "cluster"
check "hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (run scripts/bootstrap.sh --until cluster)"
# Kustomization infra present at all? Without it every wait below is a single attempt (fast FAIL list).
if k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io infra >/dev/null 2>&1; then W=900; else W=1; fi
info "infra" "Kustomization infra present: $([[ $W == 1 ]] && echo no || echo yes)"

step "Kustomization infra"
ks_infra_ok() {
  k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io infra \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}{"\n"}' 2>/dev/null
  cond_ready kustomizations.kustomize.toolkit.fluxcd.io "$FS" infra
}
check "Kustomization infra Ready" wait_for "$W" 15 ks_infra_ok

step "agent-sandbox"
crd_ok() {
  local est vers
  est="$(k get crd sandboxes.agents.x-k8s.io -o jsonpath='{.status.conditions[?(@.type=="Established")].status}')" || return 1
  vers="$(k get crd sandboxes.agents.x-k8s.io -o jsonpath='{range .spec.versions[*]}{.name}:{.served}:{.storage} {end}')"
  echo "Established=$est versions=$vers"
  [[ $est == True && " $vers" == *" v1beta1:true:"* ]]
}
check "CRD sandboxes.agents.x-k8s.io Established (v1beta1)" wait_for "$W" 10 crd_ok
sandbox_ctrl_ok() {
  local img pol
  img="$(k -n "$AS" get deploy agent-sandbox-controller -o jsonpath='{.spec.template.spec.containers[0].image}')" || return 1
  pol="$(k -n "$AS" get deploy agent-sandbox-controller -o jsonpath='{.spec.template.spec.containers[0].imagePullPolicy}')"
  echo "image=$img pullPolicy=$pol"
  [[ $img == "$SANDBOX_IMG" && $pol == IfNotPresent ]] && locked_ref "$img" || return 1
  timeout 70 kubectl --context "$HR_CONTEXT" -n "$AS" rollout status deploy/agent-sandbox-controller --timeout=60s
}
check "agent-sandbox-controller rolled out (image tag v1.0.15)" wait_for "$W" 10 sandbox_ctrl_ok

step "kagent"
hr_kagent_ok() {
  local src ver
  k -n "$KA" get helmreleases.helm.toolkit.fluxcd.io kagent \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' 2>/dev/null | head -5
  cond_ready helmreleases.helm.toolkit.fluxcd.io "$KA" kagent || return 1
  src="$(k -n "$KA" get helmreleases.helm.toolkit.fluxcd.io kagent -o jsonpath='{.spec.chart.spec.sourceRef.kind}/{.spec.chart.spec.sourceRef.namespace}/{.spec.chart.spec.sourceRef.name}')"
  ver="$(k -n "$KA" get helmreleases.helm.toolkit.fluxcd.io kagent -o jsonpath='{.status.history[0].chartVersion}')"
  [[ -z $ver ]] && ver="$(k -n "$KA" get helmreleases.helm.toolkit.fluxcd.io kagent -o jsonpath='{.status.lastAttemptedRevision}')"
  echo "source=$src chartVersion=$ver"
  [[ $src == HelmRepository/flux-system/local-charts && $ver == 0.10.7* ]]
}
check "HelmRelease kagent/kagent 0.10.7 Ready" wait_for "$W" 15 hr_kagent_ok
kagent_pods_ok() { # a Ready pod for each of controller, ui, postgres; every container image in images.lock and IfNotPresent
  local rows want c bad=0
  rows="$(k -n "$KA" get pods -o jsonpath='{range .items[*]}{.metadata.name} {.status.conditions[?(@.type=="Ready")].status}{range .spec.containers[*]} {.image}|{.imagePullPolicy}{end}{"\n"}{end}')" || return 1
  echo "$rows"
  for want in ghcr.io/kagent-dev/kagent/controller:0.10.7 ghcr.io/kagent-dev/kagent/ui:0.10.7 docker.io/library/postgres:18.6-alpine3.23; do
    c="$(awk -v w="$want" '$2=="True"{for(i=3;i<=NF;i++){split($i,a,"|"); x=a[1]; if (x !~ /\//) x="docker.io/library/" x; else if (x !~ /^[^\/]*[.:]/) x="docker.io/" x; if (x==w) n++}} END{print n+0}' <<<"$rows")"
    echo "ready pods with $want: $c"; (( c >= 1 )) || bad=1
  done
  (( bad == 0 ))
}
check "kagent-controller, ui and postgres Ready" wait_for "$W" 10 kagent_pods_ok
no_agents_ok() { # kagent's bundled agents are off; our own BYO Agent kagent/hermes-review (apps/kagent-agents) is allowed
  local a m
  a="$(k get agents.kagent.dev -A --no-headers 2>/dev/null)" || { echo "cannot list agents.kagent.dev"; return 1; }
  a="$(awk '!($1=="kagent" && $2=="hermes-review")' <<<"$a")"
  m="$(k get modelconfigs.kagent.dev -A --no-headers 2>/dev/null)" || { echo "cannot list modelconfigs.kagent.dev"; return 1; }
  echo "agents: $(grep -c . <<<"$a" | sed 's/^0$/none/') modelconfigs: $(grep -c . <<<"$m" | sed 's/^0$/none/')"
  [[ -z $a && -z $m ]]
}
check "no bundled agents (only kagent/hermes-review) and no ModelConfig" no_agents_ok

step "image pulls"
no_pull_errors() {
  local bad
  bad="$(k get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{range .status.initContainerStatuses[*]} {.state.waiting.reason}{end}{range .status.containerStatuses[*]} {.state.waiting.reason}{end}{"\n"}{end}' \
         | grep -E 'ImagePullBackOff|ErrImagePull|ErrImageNeverPull')"
  echo "${bad:-none}"; [[ -z $bad ]]
}
check "no pod in ImagePullBackOff/ErrImageNeverPull" no_pull_errors
pulls="$(k get events -A --field-selector reason=Pulling -o jsonpath='{range .items[*]}{.metadata.namespace}/{.involvedObject.name}: {.message}{"\n"}{end}' 2>/dev/null | sort -u)"
echo "$pulls" >>"$DETAILS"
info "Pulling events" "$( [[ -z $pulls ]] && echo none || echo "$(grep -c . <<<"$pulls"): $(tr '\n' ';' <<<"$pulls")")"
imgs="$(k -n "$AS" get pods -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null; \
        k -n "$KA" get pods -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null)"
unl=""
for i in $(sort -u <<<"$imgs"); do x="$i"; [[ $x == */* ]] || x="docker.io/library/$x"; locked_ref "$x" || unl="$unl $i"; done
info "infra pod images" "$(sort -u <<<"$imgs" | tr '\n' ' ')| not in images.lock:${unl:- none}"

step "facts for later tasks"
{
  echo "# kagent Services (written by tests/check-infra.sh $(date -Is))"
  k -n "$KA" get svc -o jsonpath='{range .items[*]}{.metadata.name} {range .spec.ports[*]}{.name}:{.port}->{.targetPort} {end}{"\n"}{end}' 2>/dev/null
  ui="$(k -n "$KA" get svc -o jsonpath='{range .items[*]}{.metadata.name} {.spec.ports[0].port}{"\n"}{end}' 2>/dev/null | awk '$1 ~ /ui/{print; exit}')"
  echo "UI_SERVICE=${ui%% *}.$KA UI_PORT=${ui##* }"
} >"$OUT_DIR/facts-ui.txt"
info "kagent UI Service" "$(tail -1 "$OUT_DIR/facts-ui.txt")"

summary
[[ "$(_fails)" == 0 ]]
