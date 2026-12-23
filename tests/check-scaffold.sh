#!/usr/bin/env bash
# Scaffold check: required files, secret scan (clean + planted token + plaintext secrets file), .gitignore,
# pre-push hook. Holds on any clone or fork. Results: out/check-scaffold-results.txt (fresh per run). Never prints a secret.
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

# 1. required files
files_ok() {
  local f rc=0
  for f in README.md docs/architecture.md docs/decisions.md versions.md scripts/bootstrap.sh scripts/verify.sh \
           scripts/secret-scan.sh scripts/teardown.sh .gitignore .githooks/pre-push secrets/kustomization.yaml; do
    [[ -s $ROOT/$f ]] || { echo "missing: $f" >>"$DET"; rc=1; }
  done
  [[ -d $ROOT/clusters/local ]] || { echo "missing: clusters/local/" >>"$DET"; rc=1; }
  return $rc
}
files_ok; verdict "required files present" $?

SCAN="$ROOT/scripts/secret-scan.sh"
# 2. clean repo
if [[ -f $SCAN ]]; then bash "$SCAN" >>"$DET" 2>&1; rc=$?; else echo "secret-scan.sh missing" >>"$DET"; rc=1; fi
verdict "secret scan clean on the repo" $rc

# 3. planted ghp_ token (generated at run time, out/ is gitignored; the literal is never in a tracked file)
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

# 4. plaintext secrets/ file (no sops: / mac:), and a fake *.sops.yaml with sops:/mac: lines but a plaintext data value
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

# 5. .gitignore
g check-ignore -q out/x.txt && g check-ignore -q some/dir/test.agekey; verdict ".gitignore ignores out/ and *.agekey" $?

# 6. pre-push hook
hook_ok() {
  local h="$ROOT/.githooks/pre-push"
  [[ -f $h ]] && bash -n "$h" && grep -q 'secret-scan.sh' "$h" && [[ "$(g config --get core.hooksPath)" == .githooks ]]
}
hook_ok; verdict "pre-push hook installed" $?

p=$(grep -c '^PASS' "$RES"); f=$(grep -c '^FAIL' "$RES")
echo "SUMMARY: check-scaffold $(date -Is): $p PASS, $f FAIL" | tee -a "$RES"
[[ $f == 0 ]]
