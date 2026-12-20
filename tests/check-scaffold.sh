#!/usr/bin/env bash
# T1 scaffold check: clone/origin, main history, secret scan (clean + planted token + plaintext secrets file),
# .gitignore, pre-push hook. Results: out/check-scaffold-results.txt (fresh per run). Never prints a secret.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
OUT="$ROOT/out"; mkdir -p "$OUT"
RES="$OUT/check-scaffold-results.txt"; DET="$OUT/check-scaffold-details.log"
: >"$RES"; : >"$DET"
export GIT_TERMINAL_PROMPT=0
g() { git -c safe.directory="$ROOT" -C "$ROOT" "$@"; }
rec() { echo "$1: $2" | tee -a "$RES"; }
verdict() { if [[ $2 == 0 ]]; then rec PASS "$1"; else rec FAIL "$1"; fi; }
echo "# check-scaffold $(date -Is)" >>"$DET"

URL=https://github.com/ZliaShnur/hermes-reviewer.git
# Remote head of main recorded by the 20:35 preflight (initial README commit line).
BASE=ecc062d88bbc

# 1. clone + origin
o="$(g remote get-url origin 2>>"$DET")"
[[ -d $ROOT/.git && $o == "$URL" ]]; verdict "repo cloned, origin = $URL" $?

# 2. main has the initial README commit and is not force-rewritten
hist_ok() {
  local root base
  timeout 90 git -c safe.directory="$ROOT" -C "$ROOT" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 \
    fetch -q origin main >>"$DET" 2>&1 || { echo "fetch failed" >>"$DET"; return 1; }
  root="$(g rev-list --max-parents=0 main 2>>"$DET" | tail -1)" || return 1
  echo "root commit: $root" >>"$DET"
  g ls-tree --name-only "$root" | grep -qi '^readme' || { echo "root commit has no README" >>"$DET"; return 1; }
  base="$(g rev-parse --verify -q "$BASE^{commit}")" || { echo "base $BASE missing" >>"$DET"; return 1; }
  g merge-base --is-ancestor "$base" origin/main || { echo "base not in origin/main" >>"$DET"; return 1; }
  g merge-base --is-ancestor origin/main main || { echo "origin/main not an ancestor of local main" >>"$DET"; return 1; }
  return 0
}
hist_ok; verdict "main contains the initial README commit and is not force-rewritten" $?

SCAN="$ROOT/scripts/secret-scan.sh"
# 3. clean repo
if [[ -f $SCAN ]]; then bash "$SCAN" >>"$DET" 2>&1; rc=$?; else echo "secret-scan.sh missing" >>"$DET"; rc=1; fi
verdict "secret scan clean on the repo" $rc

# 4. planted ghp_ token (generated at run time, out/ is gitignored; the literal is never in a tracked file)
T="$OUT/scan-test"; rm -rf "$T"; mkdir -p "$T/secrets"
pfx="gh""p_"
tok="$pfx$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 36)"
printf 'token: %s\n' "$tok" >"$T/planted.txt"
planted_ok() {
  local o rc
  [[ -f $SCAN ]] || return 1
  o="$(bash "$SCAN" "$T/planted.txt" 2>&1)"; rc=$?
  if grep -qF "$tok" <<<"$o"; then echo "scan output leaked the planted value" >>"$DET"; return 1; fi
  echo "$o" >>"$DET"
  [[ $rc == 1 ]] && grep -q '^FAIL: secret scan: .*planted.txt' <<<"$o"
}
planted_ok; verdict "secret scan catches a planted ghp_ token" $?

# 5. plaintext secrets/ file (no sops: / mac:), and a fake *.sops.yaml with sops:/mac: lines but a plaintext data value
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: demo\nstringData:\n  token: not-a-real-value\n' >"$T/secrets/plain.yaml"
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: demo\ndata:\n  token: bm90LWEtcmVhbC12YWx1ZQ==\nsops:\n  mac: fake\n' >"$T/secrets/fake.sops.yaml"
plain_ok() {
  local o rc
  [[ -f $SCAN ]] || return 1
  o="$(bash "$SCAN" "$T/secrets/plain.yaml" 2>&1)"; rc=$?
  echo "$o" >>"$DET"
  [[ $rc == 1 ]] && grep -q '^FAIL: secret scan: .*plain.yaml' <<<"$o" || return 1
  o="$(bash "$SCAN" "$T/secrets/fake.sops.yaml" 2>&1)"; rc=$?
  echo "$o" >>"$DET"
  [[ $rc == 1 ]] && grep -q '^FAIL: secret scan: .*fake.sops.yaml:secrets-plaintext-value' <<<"$o"
}
plain_ok; verdict "secret scan catches a plaintext secrets/ file (plain and fake-sops)" $?
rm -rf "$T"

# 6. .gitignore
g check-ignore -q out/x.txt && g check-ignore -q some/dir/test.agekey; verdict ".gitignore ignores out/ and *.agekey" $?

# 7. pre-push hook
hook_ok() {
  local h="$ROOT/.githooks/pre-push"
  [[ -f $h ]] && bash -n "$h" && grep -q 'secret-scan.sh' "$h" && [[ "$(g config --get core.hooksPath)" == .githooks ]]
}
hook_ok; verdict "pre-push hook installed" $?

p=$(grep -c '^PASS' "$RES"); f=$(grep -c '^FAIL' "$RES")
echo "SUMMARY: check-scaffold $(date -Is): $p PASS, $f FAIL" | tee -a "$RES"
[[ $f == 0 ]]
