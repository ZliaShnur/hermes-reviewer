#!/usr/bin/env bash
# Task 3 gate: host bootstrap + kind cluster `hermes` (gVisor runtime, model relay, local chart registry, offline images).
# The RuntimeClass gvisor pod test lives in tests/check-flux.sh (Flux creates the RuntimeClass).
# Results: out/check-cluster-results.txt, details out/check-cluster-details.log.
# Usage: bash tests/check-cluster.sh        (GVISOR_PLATFORM default ptrace; HR_CACHE as for bootstrap)
set -u
HR_NAME=check-cluster
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"
source "$HR_ROOT/scripts/lib/locks.sh"
source "$HR_ROOT/scripts/lib/load-images.sh"
GVISOR_PLATFORM="${GVISOR_PLATFORM:-ptrace}"
NODE_DIGEST="sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
NODE_IMAGE="kindest/node:v1.37.0@$NODE_DIGEST"

step "Docker network"
check "Docker network kind has gateway 172.30.0.1" \
  bash -c "timeout 20 docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' | grep -qw 172.30.0.1"

step "cluster"
cluster_up() { timeout 30 kind get clusters 2>/dev/null | grep -qx "$HR_CLUSTER" && hr_up; }
check "kind cluster hermes is up" cluster_up \
  || stop "no ready cluster hermes: skipping the cluster checks so they don't fail for the same reason."

node_image_ok() {
  local cfg id
  cfg="$(timeout 20 docker inspect "$HR_NODE" -f '{{.Config.Image}}')"; id="$(timeout 20 docker inspect "$HR_NODE" -f '{{.Image}}')"
  echo "node Config.Image=$cfg Image=$id"
  [[ $id == "$NODE_DIGEST" && $cfg == *"@$NODE_DIGEST" ]]
}
check "node image is kindest/node:v1.37.0@sha256:a1ed56cf..." node_image_ok

runsc_ok() {
  timeout 30 docker exec "$HR_NODE" containerd config dump > "$OUT_DIR/facts/containerd-config.toml" || return 1
  grep -q 'runtimes.runsc' "$OUT_DIR/facts/containerd-config.toml" \
    && grep -q '/etc/containerd/runsc.toml' "$OUT_DIR/facts/containerd-config.toml" \
    && timeout 20 docker exec "$HR_NODE" grep -q "platform = \"$GVISOR_PLATFORM\"" /etc/containerd/runsc.toml
}
check "containerd knows the runsc handler with platform $GVISOR_PLATFORM" runsc_ok

relay_ok() {
  timeout 10 curl -fsS -m 5 http://172.30.0.1:11435/api/version | grep -q version \
    && timeout 20 docker exec "$HR_NODE" curl -fsS -m 5 http://172.30.0.1:11435/api/version | grep -q version
}
check "model relay 172.30.0.1:11435 answers /api/version" relay_ok

step "local chart registry"
REG_D="$(registry_row | awk '{print $2}')"
SERVED=(); MISSING=()
while read -r n v _ <&3; do
  if [[ -s $(chart_file "$n" "$v") ]]; then SERVED+=("$n $v"); else MISSING+=("$n $v"); fi
done 3< <(lock_rows "$LOCK_DIR/charts.lock")
registry_ok() {
  registry_spec_ok "$REG_D" || { echo "kind-registry does not match the spec (image $REG_D, network kind, $HR_REG_IP)"; return 1; }
  local c
  for c in "${SERVED[@]}"; do chart_served ${c% *} ${c#* } || { echo "not served: $c"; return 1; }; done
}
check "kind-registry serves $(IFS=,; echo "${SERVED[*]}" | sed 's/,/, /g')" registry_ok
for c in "${MISSING[@]}"; do info "kind-registry" "chart $c not cached yet: not checked"; done

step "images"
node_rows_ok() {
  local ref d tar where bad=0
  while read -r ref d tar where _; do
    [[ $where == where=node ]] || continue
    if node_has "$ref" "$d"; then echo "ok $ref"; else echo "MISSING $ref want $d node=$(node_digest "$ref")"; bad=1; fi
  done < <(lock_rows "$LOCK_DIR/images.lock")
  return $bad
}
check "every images.lock ref present on the node" node_rows_ok
while read -r ref d tar where _; do
  [[ $where == where=docker ]] || continue
  docker_has "$ref" "$d" && info "docker" "$ref present (${d:7:12})" || info "docker" "$ref missing in docker"
done < <(lock_rows "$LOCK_DIR/images.lock")
hermes_ok() { hermes_pinned_docker && node_has "$HR_HERMES_PINNED" "$HR_HERMES_DIGEST"; }
check "Hermes pinned tag maps to digest b0e5bdb03849" hermes_ok

step "entry port"
entry_ok() {
  [[ "$(timeout 20 docker port "$HR_NODE" 30080/tcp)" == "127.0.0.1:18080" ]] \
    && ss -Hltn 'sport = :18080' | grep -q '127.0.0.1:18080'
}
check "127.0.0.1:18080 is bound by the kind node" entry_ok

step "idempotency"
idem_ok() {
  local f="$OUT_DIR/facts/bootstrap-runs.log" a b now
  [[ -s $f ]] || { echo "no bootstrap runs recorded"; return 1; }
  a="$(grep 'until=cluster only= ' "$f" | tail -2 | head -1)"; b="$(grep 'until=cluster only= ' "$f" | tail -1)"
  now="$(timeout 20 docker inspect "$HR_NODE" -f '{{.Created}}')"
  echo "previous: $a"; echo "last: $b"; echo "node created: $now"
  [[ -n $a && $a != "$b" ]] || return 1
  [[ $a == *" rc=0 "* && $b == *" rc=0 "* && $b == *" cluster=reused "* ]] || return 1
  [[ ${a##*node_created=} == "$now" && ${b##*node_created=} == "$now" ]]
}
check "bootstrap is idempotent (second run --until cluster exits 0, cluster not recreated)" idem_ok

summary
[[ "$(_fails)" == 0 ]]
