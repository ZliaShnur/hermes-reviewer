#!/usr/bin/env bash
# check-docs.sh - the documentation is complete and safe to publish: README covers every script and both inputs,
# docs/decisions.md has the required sections and length, the walkthrough carries real output, no private paths are
# linked, and the secret scan is clean. No cluster use. Results: out/check-docs-results.txt, details out/check-docs-details.log.
set -u
HR_NAME=check-docs
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 2
DOCS=(README.md versions.md REVIEW_GUIDE.md docs/decisions.md docs/architecture.md docs/walkthrough.md)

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
  for w in 'pr-bridge' 'open-sample-pr.sh' 'Pull requests' 'Contents' 'Ollama'; do
    grep -qiF "$w" README.md || { echo "README lacks: $w"; miss=1; }
  done
  return $miss
}
check "README lists both GitHub inputs and the Ollama prerequisite" readme_inputs

decisions_ok() {
  local f=docs/decisions.md n s miss=0
  [[ -f $f ]] || { echo "$f missing"; return 1; }
  n=$(wc -l <"$f"); echo "$f: $n lines"
  (( n <= 120 )) || { echo "more than 120 lines"; miss=1; }
  for s in 'Diagram' 'Choices' 'Rejected' 'Did not work (the )?first time' 'Limits' 'Next'; do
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

architecture_ok() {
  local f miss=0
  [[ -s docs/architecture.md ]] || { echo "docs/architecture.md missing"; miss=1; }
  [[ -e docs/design.md ]] && { echo "docs/design.md still exists"; miss=1; }
  for f in "${DOCS[@]}"; do
    [[ -f $f ]] || continue
    grep -nF 'design.md' "$f" && { echo "link to design.md in $f"; miss=1; }
  done
  return $miss
}
check "docs/architecture.md exists; no design.md and no link to it" architecture_ok

# Build-history ids, our hardware and private folder names do not belong in published docs.
no_build_ids() {
  local f hit=0 re='3090|RTX|[Ss]pike|working-notes|\bT1[0-3]?\b|\bQ[0-9]{2}\b'
  for f in "${DOCS[@]}"; do
    [[ -f $f ]] || continue
    if grep -nE "$re" "$f"; then echo "build-history id / hardware / private name in $f"; hit=1; fi
  done
  return $hit
}
check "README and docs carry no build-history ids, hardware or private names" no_build_ids

mermaid_closed() {
  local f bad=0
  for f in "${DOCS[@]}"; do
    [[ -f $f ]] || continue
    awk -v F="$f" '/^```mermaid[[:space:]]*$/ { if (m) { print F": nested mermaid at line "NR; e=1 } m=1; s=NR; next }
                   /^```[[:space:]]*$/ { if (m) m=0; next }
                   END { if (m) { print F": mermaid block from line "s" not closed"; e=1 } exit e }' "$f" || bad=1
  done
  return $bad
}
check "every mermaid block in README and docs is closed" mermaid_closed

scan_ok() {
  local out rc
  out="$(timeout 120 bash scripts/secret-scan.sh 2>&1)"; rc=$?
  echo "$out" | grep -E '^(FAIL|secret scan:)'
  [[ $rc == 0 ]] && echo "$out" | grep -q '^secret scan: clean'
}
check "secret scan clean" scan_ok
summary
