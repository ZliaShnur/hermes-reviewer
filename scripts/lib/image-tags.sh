#!/usr/bin/env bash
# image-tags.sh - source tags of the locally built images. Run: prints `relay=<sha12>` and `pr-bridge=<sha12>`.
# Sourced: defines HR_IMAGES, hr_image_repo X, hr_image_tag X, hr_image_ref X (prints nothing).
# Tag = first 12 hex chars of sha256 over the `sha256sum` lines ("<sha256 of content>  <relative path>") of every
# file under images/<x>/, sorted by relative path in LC_ALL=C byte order. Only paths and contents count (no mtimes,
# owners or modes), so the same tree gives the same tag on every machine. Ignored: __pycache__/, *.pyc, .gitkeep.
_HR_TAGS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HR_IMAGES=(relay pr-bridge)

hr_image_repo() {
  case "$1" in
    relay) echo localhost/hermes-relay ;;
    pr-bridge) echo localhost/pr-bridge ;;
    *) echo "image-tags: unknown image '$1'" >&2; return 1 ;;
  esac
}

hr_image_tag() {
  local d="$_HR_TAGS_ROOT/images/$1" h
  [[ -f $d/Dockerfile ]] || { echo "image-tags: images/$1/Dockerfile missing" >&2; return 1; }
  h="$(set -o pipefail; cd "$d" &&
       find . -type f ! -name .gitkeep ! -name '*.pyc' ! -path '*/__pycache__/*' -printf '%P\0' |
       LC_ALL=C sort -z | xargs -0 -r env LC_ALL=C sha256sum -- | LC_ALL=C sha256sum)" || return 1
  [[ $h =~ ^[0-9a-f]{64} ]] || { echo "image-tags: no hash for images/$1" >&2; return 1; }
  echo "${h:0:12}"
}

hr_image_ref() { local r t; r="$(hr_image_repo "$1")" && t="$(hr_image_tag "$1")" && echo "$r:$t"; }

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  set -u
  for x in "${HR_IMAGES[@]}"; do
    t="$(hr_image_tag "$x")" || exit 1
    echo "$x=$t"
  done
fi
