#!/usr/bin/env bash
# Prefetch check: every bootstrap/*.lock row is cached in $HR_CACHE and verifies (digest / sha256), and
# 127.0.0.1:18080 (the entry port) is free or bound by hermes-control-plane. Read-only: fetches nothing.
# Results: out/check-prefetch-results.txt (fresh per run).
set -u
HR_NAME=check-prefetch
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
source "$HR_ROOT/scripts/lib/locks.sh"
echo "# check-prefetch $(date -Is) HR_CACHE=$HR_CACHE" >>"$DETAILS"

for f in images charts tools; do
  [[ -s $LOCK_DIR/$f.lock ]] || _rec FAIL "lock bootstrap/$f.lock exists"
done

while read -r ref digest tar where _ <&3; do
  if image_ok "$ref" "$digest" "$tar" "$where" </dev/null; then _rec PASS "cached $ref"
  else _rec FAIL "cached $ref ($tar $where)"; fi
done 3< <(lock_rows "$LOCK_DIR/images.lock")

while read -r name version sha source _ <&3; do
  if sha_ok "$(chart_file "$name" "$version")" "$sha"; then _rec PASS "cached chart $name $version (sha256 ok)"
  else _rec FAIL "cached chart $name $version ($source)"; fi
done 3< <(lock_rows "$LOCK_DIR/charts.lock")

while read -r name version url sha _ <&3; do
  if sha_ok "$(tool_file "$name" "$version" "$url")" "$sha"; then _rec PASS "cached tool $name $version (sha256 ok)"
  else _rec FAIL "cached tool $name $version ($url)"; fi
done 3< <(lock_rows "$LOCK_DIR/tools.lock")

entry_port_ok() {
  local p
  timeout 10 ss -Hltn 'sport = :18080' | grep -q . || return 0
  p="$(timeout 20 docker port hermes-control-plane 30080/tcp 2>/dev/null)"; echo "hermes-control-plane 30080/tcp: $p"
  grep -qx '127\.0\.0\.1:18080' <<<"$p" && return 0
  echo "port 18080 in use:"; timeout 10 ss -Hltnp 'sport = :18080'; return 1
}
check "127.0.0.1:18080 free or bound by hermes-control-plane" entry_port_ok

summary
[[ "$(_fails)" == 0 ]]
