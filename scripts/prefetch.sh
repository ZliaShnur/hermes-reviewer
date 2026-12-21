#!/usr/bin/env bash
# Fetch every bootstrap/*.lock row into $HR_CACHE: resumable and idempotent (rows whose sha256 / digest already
# verify are skipped; files resume with curl -C -, image layers resume inside fetch-oci.py).
# Order: everything the cluster, Flux and the sandbox need first; the Envoy Gateway chart and images last.
# Prints "PASS: cached <ref>" per images.lock row, "PASS: cached chart|tool ..." per charts/tools row.
# Results: out/prefetch-results.txt, details out/prefetch-details.log.
# Usage: HR_CACHE=/path bash scripts/prefetch.sh        (default HR_CACHE=$HOME/.cache/hermes-reviewer)
set -u
HR_NAME=prefetch
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$HR_ROOT/scripts/lib/locks.sh"
export HR_CACHE
FETCH="$HR_ROOT/scripts/lib/fetch-oci.py"
mkdir -p "$HR_CACHE/oci" "$HR_CACHE/charts" "$HR_CACHE/tools" "$HR_CACHE/blobs"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
echo "# prefetch $(date -Is) HR_CACHE=$HR_CACHE" >>"$DETAILS"
for f in images charts tools; do [[ -s $LOCK_DIR/$f.lock ]] || stop "bootstrap/$f.lock missing"; done

curl_file() { # URL FILE : resumable download into FILE.part
  timeout 3600 curl -fSL --retry 5 --retry-all-errors --connect-timeout 20 -C - -o "$2.part" "$1"
}
fetch_tool() { # NAME VERSION URL SHA
  local f; f="$(tool_file "$1" "$2" "$3")"
  if ! sha_ok "$f" "$4"; then
    info "fetch tool $1 $2" "$3"
    if retry 3 10 curl_file "$3" "$f"; then
      if sha_ok "$f.part" "$4"; then mv -f "$f.part" "$f"
      else echo "sha256 mismatch after a complete download, removed: $f.part" >>"$DETAILS"; rm -f "$f.part"; fi
    else echo "download incomplete, kept for resume: $f.part" >>"$DETAILS"; fi
  fi
  if sha_ok "$f" "$4"; then _rec PASS "cached tool $1 $2 (sha256 ok)"; else _rec FAIL "cached tool $1 $2 ($3)"; fi
}

HELM=""
helm_bin() {
  [[ -n $HELM ]] && return 0
  local n v u s
  read -r n v u s < <(lock_rows "$LOCK_DIR/tools.lock" | awk '$1=="helm"')
  sha_ok "$(tool_file "$n" "$v" "$u")" "$s" || return 1
  tar -xzf "$(tool_file "$n" "$v" "$u")" -C "$WORK" linux-amd64/helm && HELM="$WORK/linux-amd64/helm"
}
helm_pull() { timeout 900 "$HELM" pull "$1" --version "$2" -d "$WORK/charts"; }
fetch_chart() { # NAME VERSION SHA SOURCE
  local f; f="$(chart_file "$1" "$2")"
  if ! sha_ok "$f" "$3"; then
    info "fetch chart $1 $2" "$4"
    mkdir -p "$WORK/charts"
    if [[ $4 == oci://* ]] && helm_bin && retry 3 10 helm_pull "$4" "$2" && [[ -s $WORK/charts/$1-$2.tgz ]]; then
      if sha_ok "$WORK/charts/$1-$2.tgz" "$3"; then mv -f "$WORK/charts/$1-$2.tgz" "$f"
      else echo "chart $1 $2: pulled file does not match the locked sha256" >>"$DETAILS"; fi
    fi
  fi
  if sha_ok "$f" "$3"; then _rec PASS "cached chart $1 $2 (sha256 ok)"; else _rec FAIL "cached chart $1 $2 ($4)"; fi
}

fetch_image() { # REF DIGEST TARFILE WHERE
  # Every row, where=docker too, must end up as a verified tar in the cache: a fresh host has no docker images
  # (bootstrap's load_docker_row loads where=docker rows from these tars). Docker's own copy does not count here.
  local fref="$1"
  [[ $fref == *@* ]] || fref="$1@$2"
  if ! image_tar_ok "$3" "$2"; then
    info "fetch image $1" "$2 -> $3"
    timeout 7200 python3 "$FETCH" fetch "$fref" >>"$DETAILS" 2>&1 || echo "fetch-oci failed for $fref" >>"$DETAILS"
    [[ -s $HR_CACHE/$3 ]] || echo "fetch-oci wrote no $HR_CACHE/$3 for $fref" >>"$DETAILS"
  fi
  if image_tar_ok "$3" "$2"; then _rec PASS "cached $1"; else _rec FAIL "cached $1 ($3 $4)"; fi
}

# pass 1: everything except Envoy; pass 2: Envoy Gateway chart + images
for pass in 1 2; do
  step "pass $pass ($([[ $pass == 1 ]] && echo 'cluster, Flux, sandbox, apps' || echo 'Envoy Gateway'))"
  while read -r n v u s _ <&3; do
    is_envoy "$n $u" && [[ $pass == 1 ]] && continue; is_envoy "$n $u" || [[ $pass == 1 ]] || continue
    fetch_tool "$n" "$v" "$u" "$s" </dev/null
  done 3< <(lock_rows "$LOCK_DIR/tools.lock")
  while read -r n v s src _ <&3; do
    is_envoy "$n $src" && [[ $pass == 1 ]] && continue; is_envoy "$n $src" || [[ $pass == 1 ]] || continue
    fetch_chart "$n" "$v" "$s" "$src" </dev/null
  done 3< <(lock_rows "$LOCK_DIR/charts.lock")
  while read -r ref d tar where _ <&3; do
    is_envoy "$ref" && [[ $pass == 1 ]] && continue; is_envoy "$ref" || [[ $pass == 1 ]] || continue
    fetch_image "$ref" "$d" "$tar" "$where" </dev/null
  done 3< <(lock_rows "$LOCK_DIR/images.lock")
done

summary
[[ "$(_fails)" == 0 ]]
