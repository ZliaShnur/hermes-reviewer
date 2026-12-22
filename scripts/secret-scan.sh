#!/usr/bin/env bash
# secret-scan.sh [PATH...] - refuse tokens, keys and private paths before anything reaches the public repo.
# Default file set: git ls-files + staged + untracked-not-ignored. One "FAIL: secret scan: <file>:<rule>" per hit,
# exit 1 on any hit. Never prints the matched value (grep -l only). Used by .githooks/pre-push and commit-push.sh.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
# G3: literal scan of EVERY GitHub token file (pr-bridge, sample-PR, push, old spike PAT). HR_PAT_FILES (space-separated)
# replaces the list; HR_PAT_FILE, if set, is added. Missing files are skipped; at least one must be readable + non-empty.
SD=/mnt/c/Dev/Hermes/secrets
read -r -a PAT_FILES <<<"${HR_PAT_FILES:-$SD/github-pat-pr-bridge.txt $SD/github-pat-sample-pr.txt $SD/github-pat-push.txt $SD/github-pat-spike.txt}"
[[ -n ${HR_PAT_FILE:-} ]] && PAT_FILES+=("$HR_PAT_FILE")
g() { git -c safe.directory="$ROOT" -C "$ROOT" "$@"; }

# Rule literals are built by concatenation so this file never matches its own rules.
RE_FINEGRAINED='github''_pat_[A-Za-z0-9_]{20,}'
RE_CLASSIC='gh''p_[A-Za-z0-9]{30,}'
LIT_AGE='AGE-SECRET''-KEY-'
LIT_DUMMY='DUMMY-PLAIN''TEXT-'

FAILS=0
fail() { echo "FAIL: secret scan: $1:$2"; FAILS=$((FAILS + 1)); }

# ---- file set
FILES=()
if (( $# > 0 )); then
  for f in "$@"; do FILES+=("$f"); done
else
  while IFS= read -r -d '' f; do FILES+=("$f"); done < <(
    { g ls-files -z; g diff --cached --name-only -z --diff-filter=ACMR; g ls-files -z --others --exclude-standard; } |
      sort -zu)
fi
EXIST=()
for f in "${FILES[@]}"; do [[ -f $f ]] && EXIST+=("$f"); done

# ---- path rules (private material never goes public)
for f in "${FILES[@]}"; do
  p="${f#./}"
  case "$p" in
    spikes/*|*/spikes/*)                       fail "$p" "path:spikes" ;;
    docs/working-notes/*|*/docs/working-notes/*) fail "$p" "path:docs/working-notes" ;;
    docs/research/*|*/docs/research/*)         fail "$p" "path:docs/research" ;;
    docs/assignment/*|*/docs/assignment/*)     fail "$p" "path:docs/assignment" ;;
  esac
  # secrets/*.yaml must be SOPS-encrypted (sops: and mac: present)
  if [[ $p =~ (^|/)secrets/[^/]+\.ya?ml$ && -f $f ]]; then
    if [[ $p =~ (^|/)secrets/kustomization\.ya?ml$ ]]; then
      # the kustomize resource list is the one plain file allowed there. Allowlist: every non-blank, non-comment
      # line is apiVersion, kind Kustomization, resources: or "  - <name>.sops.yaml" (no ---, no generators)
      if ! grep -qx 'kind: Kustomization' "$f" \
         || grep -vE '^[[:space:]]*(#.*)?$' "$f" \
            | grep -qvxE 'apiVersion: kustomize\.config\.k8s\.io/v1beta1|kind: Kustomization|resources:|  - [A-Za-z0-9._-]+\.sops\.yaml'; then
        fail "$p" "secrets-kustomization-not-plain-list"
      fi
    else
      grep -qE '^sops:' "$f" && grep -qE '^[[:space:]]+mac:' "$f" || fail "$p" "secrets-not-sops-encrypted"
      # every data/stringData value must be an ENC[AES256_GCM,...] string (fake sops:/mac: lines are not enough)
      awk '/^(data|stringData):/{d=1;next} /^[^ ]/{d=0} d && /^[ ]+[^ ]/{n++; sub(/^[ ]+[^:]+:[ ]*/,""); if ($0 !~ /^ENC\[AES256_GCM,/) bad++}
           END{exit !(n>0 && bad==0)}' "$f" || fail "$p" "secrets-plaintext-value"
    fi
  fi
done

# ---- content rules (file names only, never the matched text)
scan_re() {  # RULE GREP-ARGS... ; runs grep -l over EXIST
  local rule="$1" hit; shift
  (( ${#EXIST[@]} )) || return 0
  while IFS= read -r hit; do [[ -n $hit ]] && fail "$hit" "$rule"; done < <(
    printf '%s\0' "${EXIST[@]}" | xargs -0 grep -l -a "$@" -- 2>/dev/null)
}
scan_re "github-fine-grained-pat" -E -e "$RE_FINEGRAINED"
scan_re "github-classic-pat"      -E -e "$RE_CLASSIC"
scan_re "age-secret-key"          -F -e "$LIT_AGE"
scan_re "dummy-plaintext-marker"  -F -e "$LIT_DUMMY"

# literal content of every PAT file: ONE pattern file in /dev/shm (0600), CR/LF stripped, empty lines removed
PATS=""
cleanup() { [[ -n $PATS ]] && rm -f "$PATS"; }
trap cleanup EXIT
umask 077
NPAT=0
if PATS="$(mktemp /dev/shm/hrscan.XXXXXX 2>/dev/null)"; then
  for pf in "${PAT_FILES[@]}"; do
    [[ -r $pf && -s $pf ]] || continue
    tr -d '\r' <"$pf" | grep -v '^[[:space:]]*$' >>"$PATS" 2>/dev/null && NPAT=$((NPAT + 1))
  done
  if [[ -s $PATS ]] && (( NPAT > 0 )); then scan_re "pat-file-literal" -F -f "$PATS"
  else echo "FAIL: secret scan: no pat-file readable"; FAILS=$((FAILS + 1)); fi
else
  echo "FAIL: secret scan: no tmpfs for the pattern file"; FAILS=$((FAILS + 1))
fi

if (( FAILS > 0 )); then echo "secret scan: $FAILS hit(s) in ${#FILES[@]} file(s)"; exit 1; fi
echo "secret scan: clean (${#FILES[@]} file(s), $NPAT pat file(s))"
exit 0
