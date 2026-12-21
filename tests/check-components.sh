#!/usr/bin/env bash
# T6 component check: the pr-review plugin, pr-bridge and the A2A relay compile and pass their offline self-tests
# (python3 in WSL, fake tokens generated inside the self-tests), the root REVIEW_GUIDE.md is the plugin's guide,
# and `scripts/bootstrap.sh --only build` builds both images offline, tags them localhost/<x>:<src12> and loads
# them into the kind node; the images run as uid 65532 with a read-only root.
# Results: out/check-components-results.txt (fresh per run); details: out/check-components-details.log.
set -u
HR_NAME=check-components
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
cd "$HR_ROOT" || exit 1
export PYTHONDONTWRITEBYTECODE=1   # no __pycache__ in images/<x>/ (it would not change the tag, but stay clean)
PY="${PYTHON:-python3}"
PLUGIN=apps/hermes/plugin
SRCS=("$PLUGIN/__init__.py" "$PLUGIN/core.py" "$PLUGIN/selftest.py"
      images/pr-bridge/bridge.py images/pr-bridge/selftest.py images/relay/relay.py images/relay/selftest.py)

# 1. compile (in memory: no .pyc written)
compile_all() {
  "$PY" - "${SRCS[@]}" <<'EOF'
import sys
for f in sys.argv[1:]:
    with open(f, encoding="utf-8") as fh:
        compile(fh.read(), f, "exec")
    print("compiled", f)
EOF
}
check "plugin, bridge, relay compile" compile_all

# run_selftest NAME FILE : output to out/selftest-NAME.txt and the details log; returns the exit code
run_selftest() {
  local o="$OUT_DIR/selftest-$1.txt" rc
  timeout 120 "$PY" "$2" >"$o" 2>&1; rc=$?
  { echo "> selftest $1 ($2) rc=$rc"; cat "$o"; } >>"$DETAILS"
  return $rc
}

# 2-3. plugin selftest; it includes the A14 assertion (11 valid findings -> "at most 10 findings")
run_selftest plugin "$PLUGIN/selftest.py"; rc=$?
[[ $rc == 0 ]] && grep -qx 'SELFTEST-OK plugin' "$OUT_DIR/selftest-plugin.txt"; verdict "plugin selftest" $?
grep -qx 'MAX_FINDINGS = 10' "$PLUGIN/core.py" &&
  grep -qx 'PASS: save_review rejects 11 findings (at most 10 findings)' "$OUT_DIR/selftest-plugin.txt"
verdict "plugin rejects 11 findings (MAX_FINDINGS 10)" $?

# 4. pr-bridge selftest (fake GitHub on 127.0.0.1 + fake kagent sender)
run_selftest pr-bridge images/pr-bridge/selftest.py; rc=$?
[[ $rc == 0 ]] && grep -qx 'SELFTEST-OK pr-bridge' "$OUT_DIR/selftest-pr-bridge.txt"
verdict "pr-bridge selftest (fake GitHub + fake kagent)" $?

# 5. relay selftest (fake Hermes A2A 1.0)
run_selftest relay images/relay/selftest.py; rc=$?
[[ $rc == 0 ]] && grep -qx 'SELFTEST: 0 FAIL' "$OUT_DIR/selftest-relay.txt"; verdict "relay selftest" $?

# 6. root guide = plugin guide, byte for byte
check "root REVIEW_GUIDE.md identical to apps/hermes/plugin/REVIEW_GUIDE.md" cmp REVIEW_GUIDE.md "$PLUGIN/REVIEW_GUIDE.md"

# 7. build + load through bootstrap (own results file out/bootstrap-results.txt; output into our details log)
source scripts/lib/image-tags.sh
REF_RELAY="$(hr_image_ref relay)"; REF_BRIDGE="$(hr_image_ref pr-bridge)"
echo "> expected refs: ${REF_RELAY:-?} ${REF_BRIDGE:-?}" >>"$DETAILS"
on_node() { docker exec "$HR_NODE" ctr -n k8s.io images ls -q 2>/dev/null | grep -Eq "(^|/)$1\$"; }
built_ok() {
  [[ -f scripts/bootstrap.sh ]] || { echo "scripts/bootstrap.sh missing"; return 1; }
  [[ -n $REF_RELAY && -n $REF_BRIDGE ]] || { echo "image-tags.sh gave no tag"; return 1; }
  bash scripts/bootstrap.sh --only build || { echo "bootstrap.sh --only build failed"; return 1; }
  local r
  for r in "$REF_RELAY" "$REF_BRIDGE"; do
    docker image inspect "$r" >/dev/null || { echo "$r not in docker"; return 1; }
    on_node "$r" || { echo "$r not on node $HR_NODE"; return 1; }
  done
}
built_ok >>"$DETAILS" 2>&1
verdict "images built and loaded: ${REF_RELAY:-localhost/hermes-relay:?}, ${REF_BRIDGE:-localhost/pr-bridge:?}" $?

# 8. uid 65532 and read-only root (no network, /tmp as tmpfs like the manifests' emptyDir): the image USER, the
#    live uid/gid, "/" mounted ro, and the image's own selftest passing under those limits.
PYRO="$(cat <<'EOF'
import os, sys
assert (os.getuid(), os.getgid()) == (65532, 65532), (os.getuid(), os.getgid())
with open("/proc/mounts") as f:
    root = [l.split() for l in f if l.split()[1:2] == ["/"]]
assert root and "ro" in root[-1][3].split(","), root
print("uid 65532, / mounted ro")
EOF
)"
runtime_ok() {
  local r u
  for r in "$REF_RELAY" "$REF_BRIDGE"; do
    u="$(docker image inspect -f '{{.Config.User}}' "$r")" || return 1
    [[ $u == 65532:65532 ]] || { echo "$r: USER is '$u'"; return 1; }
    docker run --rm --network none --read-only --tmpfs /tmp --entrypoint python "$r" -c "$PYRO" || return 1
    docker run --rm --network none --read-only --tmpfs /tmp -e PYTHONDONTWRITEBYTECODE=1 \
      --entrypoint python "$r" /app/selftest.py || { echo "$r: selftest failed in the image"; return 1; }
  done
}
runtime_ok >>"$DETAILS" 2>&1; verdict "images run as uid 65532 with read-only root" $?

summary
! grep -q '^FAIL' "$RESULTS"
