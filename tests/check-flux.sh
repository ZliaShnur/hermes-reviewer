#!/usr/bin/env bash
# check-flux.sh - Flux v2.10.2, the crds and secrets Kustomizations, SOPS/age secret handling and the gVisor RuntimeClass.
# Results: out/check-flux-results.txt (PASS/FAIL/INFO/STOP), details out/check-flux-details.log.
# Never prints a secret value: tokens are compared inside functions by sha256 only.
set -u
HR_NAME=check-flux
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 2

PAT_FILE="${HR_PAT_FILE:-/mnt/c/Dev/Hermes/secrets/github-pat-pr-bridge.txt}"   # G3: the token bootstrap puts into Secret github-pat
AGE_KEY="${HR_AGE_KEY:-/var/lib/hermes-reviewer/age.agekey}"
FS=flux-system
SEC_NAMES=(github-pat pr-bridge-token hermes-review-tokens hermes-review-peer litellm-keys)
TEST_POD=hr-gvisor-test

k() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }
g() { timeout 30 git -c safe.directory="$HR_ROOT" -C "$HR_ROOT" "$@"; }
cond_ready() { # KIND NS NAME -> 0 when condition Ready is True
  [[ "$(k -n "$2" get "$1" "$3" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]
}

step "cluster"
check "hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (run scripts/bootstrap.sh --until cluster)"
# Flux present at all? Without it every wait below is a single attempt (fast FAIL list).
if k get ns "$FS" >/dev/null 2>&1 && k -n "$FS" get deploy source-controller >/dev/null 2>&1; then W=300; else W=1; fi
info "flux" "flux-system present: $([[ $W == 1 ]] && echo no || echo yes)"

step "Flux controllers"
controllers_ok() {
  local d want img
  for d in source-controller:v1.10.3 kustomize-controller:v1.10.3 helm-controller:v1.7.3; do
    want="ghcr.io/fluxcd/$d"
    img="$(k -n "$FS" get deploy "${d%%:*}" -o jsonpath='{.spec.template.spec.containers[0].image}')" || return 1
    echo "${d%%:*} image=$img"
    [[ $img == "$want" || $img == "$want@"* ]] || return 1
    [[ "$(k -n "$FS" get deploy "${d%%:*}" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" == True ]] || return 1
  done
  ! k -n "$FS" get deploy notification-controller >/dev/null 2>&1
}
check "Flux v2.10.2 controllers Ready (source, kustomize, helm)" wait_for "$W" 10 controllers_ok

step "GitRepository and Kustomizations"
gitrepo_ok() {
  cond_ready gitrepositories.source.toolkit.fluxcd.io "$FS" flux-system || return 1
  REV="$(k -n "$FS" get gitrepositories.source.toolkit.fluxcd.io flux-system -o jsonpath='{.status.artifact.revision}')"
  echo "revision=$REV"; [[ $REV == main@sha1:* ]]
}
REV=""
if wait_for "$W" 10 gitrepo_ok; then _rec PASS "GitRepository flux-system Ready at main@${REV#main@sha1:}"
else _rec FAIL "GitRepository flux-system Ready at main@<sha>"; fi
check "Kustomization crds Ready" wait_for "$W" 10 cond_ready kustomizations.kustomize.toolkit.fluxcd.io "$FS" crds
check "Kustomization secrets Ready" wait_for "$W" 10 cond_ready kustomizations.kustomize.toolkit.fluxcd.io "$FS" secrets

step "HelmRelease kagent-crds"
hr_crds_ok() {
  local src ver
  cond_ready helmreleases.helm.toolkit.fluxcd.io kagent kagent-crds || return 1
  src="$(k -n kagent get helmreleases.helm.toolkit.fluxcd.io kagent-crds -o jsonpath='{.spec.chart.spec.sourceRef.kind}/{.spec.chart.spec.sourceRef.namespace}/{.spec.chart.spec.sourceRef.name}')"
  ver="$(k -n kagent get helmreleases.helm.toolkit.fluxcd.io kagent-crds -o jsonpath='{.status.history[0].chartVersion}')"
  echo "source=$src chartVersion=$ver"
  [[ $src == HelmRepository/flux-system/local-charts && $ver == 0.10.7 ]]
}
check "HelmRelease kagent/kagent-crds 0.10.7 Ready (chart from local-charts)" wait_for "$W" 10 hr_crds_ok

step "RuntimeClass gvisor"
rc_ok() {
  local h l
  h="$(k get runtimeclass gvisor -o jsonpath='{.handler}')" || return 1
  l="$(k get runtimeclass gvisor -o jsonpath='{.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}')"
  echo "handler=$h label=$l"; [[ $h == runsc && $l == crds ]]
}
check "RuntimeClass gvisor reconciled by Flux (label kustomize.toolkit.fluxcd.io/name=crds)" wait_for "$W" 10 rc_ok
gvisor_pod() { # throwaway pod in default on an image already on the node; deleted afterwards
  local rc=1
  k -n default delete pod "$TEST_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
  k get runtimeclass gvisor >/dev/null 2>&1 || return 1
  k apply -f - <<EOF || return 1
apiVersion: v1
kind: Pod
metadata:
  name: $TEST_POD
  namespace: default
  labels: {app.kubernetes.io/part-of: hermes-reviewer}
spec:
  runtimeClassName: gvisor
  restartPolicy: Never
  containers:
    - name: t
      image: $HR_PROBE_IMAGE
      imagePullPolicy: Never
      command: ["dmesg"]
EOF
  local out
  if timeout 130 kubectl --context "$HR_CONTEXT" -n default wait "pod/$TEST_POD" \
       --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s; then
    out="$(k -n default logs "$TEST_POD" 2>&1)"; head -3 <<<"$out"
    grep -qi gvisor <<<"$out" && rc=0
  fi
  k -n default delete pod "$TEST_POD" --ignore-not-found --now --wait=true >/dev/null 2>&1
  return $rc
}
check "a test pod runs under gVisor (dmesg mentions gVisor)" gvisor_pod

step "secrets in Git"
# every data value is an ENC[AES256_GCM,...] string (no plaintext), sops: + mac: present, exactly the 5 planned files
values_encrypted() {
  awk '/^data:/{d=1;next} /^[^ ]/{d=0} d && /^[ ]+[^ ]/{n++; sub(/^[ ]+[^:]+:[ ]*/,""); if ($0 !~ /^ENC\[AES256_GCM,/) bad++}
       END{exit !(n>0 && bad==0)}' "$1"
}
sops_files_ok() {
  local n f extra
  for n in "${SEC_NAMES[@]}"; do
    f="secrets/$n.sops.yaml"
    [[ -s $f ]] || { echo "missing $f"; return 1; }
    grep -q '^sops:' "$f" && grep -qE '^[[:space:]]+mac:' "$f" || { echo "$f: no sops:/mac:"; return 1; }
    values_encrypted "$f" || { echo "$f: a data value is not ENC[...]"; return 1; }
    echo "$f: sops: + mac: present, all data values ENC[...]"
  done
  extra="$(ls secrets/*.yaml 2>/dev/null | grep -vxE 'secrets/(kustomization\.yaml|('"$(IFS='|'; echo "${SEC_NAMES[*]}")"')\.sops\.yaml)')"
  [[ -z $extra ]] || { echo "unexpected files: $extra"; return 1; }
}
check "every secrets/*.sops.yaml is SOPS-encrypted (sops.mac present, no plaintext data values)" sops_files_ok

step "secrets in the cluster"
tokens_keys() { [[ "$(k -n hermes-review get secret hermes-review-tokens -o json | jq '.data | length')" == 5 ]]; }
check "Secret hermes-review/hermes-review-tokens has 5 keys" wait_for "$W" 10 tokens_keys
pat_matches() { # sha256 only; neither value is printed
  local a b
  [[ -r $PAT_FILE ]] || return 1
  a="$(k -n review get secret github-pat -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null | sha256sum | cut -d' ' -f1)"
  b="$(tr -d '\r\n' <"$PAT_FILE" | sha256sum | cut -d' ' -f1)"
  [[ -n $a && $a != "$(printf '' | sha256sum | cut -d' ' -f1)" && $a == "$b" ]]
}
check "Secret review/github-pat key token decodes to the PAT file content" pat_matches

step "age key"
agekey_ok() {
  local f bad=0
  [[ "$(stat -c %a "$AGE_KEY" 2>/dev/null)" == 600 ]] || { echo "age.agekey mode is not 0600"; return 1; }
  [[ "$(stat -c %a "${AGE_KEY%/*}" 2>/dev/null)" == 700 ]] || { echo "${AGE_KEY%/*} mode is not 0700"; return 1; }
  # nothing tracked or staged looks like a key or a sops-age Secret
  while IFS= read -r f; do
    [[ -f $f ]] || continue
    case "$f" in *.agekey|*.key) echo "tracked key file: $f"; bad=1 ;; esac
    grep -qF 'AGE-SECRET''-KEY-' "$f" && { echo "age secret key text in: $f"; bad=1; }
    grep -q '^kind: Secret' "$f" && grep -q 'name: sops-age' "$f" && { echo "sops-age Secret in: $f"; bad=1; }
  done < <({ g ls-files; g diff --cached --name-only; g ls-files --others --exclude-standard; } | sort -u)
  (( bad == 0 )) || return 1
  k -n "$FS" get secret sops-age >/dev/null 2>&1 || { echo "flux-system/sops-age missing in the cluster"; return 1; }
}
check "sops-age is not in Git and age.agekey is mode 0600" agekey_ok

step "token stability"
tokens_kept() { # last two bootstrap runs recorded the same salted token fingerprint; prints only equal/differs + count
  local f="${HR_STATE_DIR:-/var/lib/hermes-reviewer}/secrets-fingerprint.log" a b n
  [[ -f $f ]] || { echo "no fingerprint log"; return 1; }
  [[ "$(stat -c %a "$f" 2>/dev/null)" == 600 ]] || { echo "fingerprint log mode is not 0600"; return 1; }
  a="$(tail -2 "$f" | head -1 | grep -o 'fp=[0-9a-f]*')"; b="$(tail -1 "$f" | grep -o 'fp=[0-9a-f]*')"
  n="$(wc -l <"$f")"
  if [[ -n $a && $a == "$b" ]]; then echo "runs=$n last two: equal"; else echo "runs=$n last two: differs"; fi
  [[ $n -ge 2 && -n $a && $a == "$b" ]]
}
check "second bootstrap run keeps tokens (salted sha256 of the decrypted tokens unchanged)" tokens_kept

summary
