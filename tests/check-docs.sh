#!/usr/bin/env bash
# check-docs.sh - the documentation is complete and safe to publish: README covers every script and both inputs,
# docs/decisions.md has the required sections and length, the walkthrough carries real output, no private paths are
# linked, and the secret scan is clean. No cluster use. Results: out/check-docs-results.txt, details out/check-docs-details.log.
set -u
HR_NAME=check-docs
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 2
DOCS=(README.md versions.md REVIEW_GUIDE.md docs/decisions.md docs/design.md docs/walkthrough.md)

readme_scripts() {
  [[ -f README.md ]] || { echo "README.md missing"; return 1; }
  local f b miss=0
  for f in scripts/*.sh; do
    b="$(basename "$f")"
    grep -qF "$b" README.md || { echo "README does not name $b"; miss=1; }
  done
  return $miss
}
check "README names every script that exists in scripts/" readme_scripts

readme_inputs() {
  [[ -f README.md ]] || { echo "README.md missing"; return 1; }
  local w miss=0
  for w in 'pr-bridge' 'open-sample-pr.sh' 'Pull requests' 'Contents' 'GPU' 'Ollama'; do
    grep -qiF "$w" README.md || { echo "README lacks: $w"; miss=1; }
  done
  return $miss
}
check "README lists both GitHub inputs and the GPU/Ollama prerequisite" readme_inputs

decisions_ok() {
  local f=docs/decisions.md n s miss=0
  [[ -f $f ]] || { echo "$f missing"; return 1; }
  n=$(wc -l <"$f"); echo "$f: $n lines"
  (( n <= 120 )) || { echo "more than 120 lines"; miss=1; }
  for s in 'Diagram' 'Choices' 'Rejected' 'Did not work first time' 'Limits' 'Next'; do
    grep -qE "^##+ +$s\b" "$f" || { echo "section missing: $s"; miss=1; }
  done
  return $miss
}
check "decisions.md ≤ 120 lines and has the sections Diagram, Choices, Rejected, Did not work first time, Limits, Next" decisions_ok

walkthrough_ok() {
  local f=docs/walkthrough.md miss=0
  [[ -f $f ]] || { echo "$f missing"; return 1; }
  grep -qE 'https://github\.com/[^ /]+/[^ /]+/pull/[0-9]+' "$f" || { echo "no review/PR URL"; miss=1; }
  grep -qF 'new pod Ready, same PVC UID' "$f" || { echo "no pod-delete stage output"; miss=1; }
  return $miss
}
check "walkthrough contains a review URL and the pod-delete stage output" walkthrough_ok

no_private_links() {
  local f hit=0
  for f in "${DOCS[@]}"; do
    [[ -f $f ]] || continue
    if grep -nE '(^|[^A-Za-z0-9_-])(spikes|working-notes|research|assignment)/' "$f"; then echo "private path in $f"; hit=1; fi
  done
  return $hit
}
check "no spikes/ working-notes/ research/ assignment paths in docs links" no_private_links

scan_ok() {
  local out rc
  out="$(timeout 120 bash scripts/secret-scan.sh 2>&1)"; rc=$?
  echo "$out" | grep -E '^(FAIL|secret scan:)'
  [[ $rc == 0 ]] && echo "$out" | grep -q '^secret scan: clean'
}
check "secret scan clean" scan_ok
summary
