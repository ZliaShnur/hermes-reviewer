#!/usr/bin/env bash
# Bootstrap the host and the kind cluster `hermes`: gVisor, Docker network, cluster, model relay, local chart registry,
# offline image load. Images and charts come from $HR_CACHE only (scripts/prefetch.sh fills it).
# Usage: bash scripts/bootstrap.sh --repo OWNER/NAME --pat-file PATH [--gvisor-platform ptrace|systrap]
#                                  [--until cluster|flux] [--only PHASE]
#   Phases, in order: prereq gvisor network cluster relay registry build images secrets flux wait
#   (--until cluster stops after images; --until flux, the default, runs all of them)
#   --only PHASE runs that phase alone. --repo / --pat-file are only required when a phase that needs them runs
#   (prereq: only checks that the PAT file is readable; secrets: reads it at run time into github-pat, never prints it;
#   flux: --repo for the fork rewrite).
# Results: out/bootstrap-results.txt (PASS/FAIL/INFO/STOP), details out/bootstrap-details.log,
#          one line per run in out/facts/bootstrap-runs.log (used by tests/check-cluster.sh for the idempotency check).
set -u
HR_NAME=bootstrap
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$HR_ROOT/scripts/lib/locks.sh"
source "$HR_ROOT/scripts/lib/load-images.sh"
source "$HR_ROOT/scripts/lib/secrets.sh"

REPO=""; PAT_FILE=""; UNTIL=""; ONLY=""
GVISOR_PLATFORM="${GVISOR_PLATFORM:-ptrace}"
GVISOR_RELEASE="${GVISOR_RELEASE:-release-20261214.0}"
KIND_VERSION="v0.33.0"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.37.0}"
NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
KIND_CONFIG="$HR_ROOT/bootstrap/kind-config.yaml"
RUNSC_TOML="/etc/hermes-reviewer/runsc.toml"
NET_SUBNET="172.30.0.0/16"; NET_GW="172.30.0.1"
ENTRY_PORT=18080
MIN_FREE_GB=40
RELAY_UNIT="hermes-ollama-relay.service"

usage() { echo "usage: bootstrap.sh --repo OWNER/NAME --pat-file PATH [--gvisor-platform ptrace|systrap] [--until cluster|flux] [--only PHASE]" >&2; exit 2; }
while (( $# )); do
  case "$1" in
    --repo)            REPO="${2:-}";            shift $(( $# > 1 ? 2 : 1 )) ;;
    --pat-file)        PAT_FILE="${2:-}";        shift $(( $# > 1 ? 2 : 1 )) ;;
    --gvisor-platform) GVISOR_PLATFORM="${2:-}"; shift $(( $# > 1 ? 2 : 1 )) ;;
    --until)           UNTIL="${2:-}";           shift $(( $# > 1 ? 2 : 1 )) ;;
    --only)            ONLY="${2:-}";            shift $(( $# > 1 ? 2 : 1 )) ;;
    -h|--help) usage ;;
    *) echo "bootstrap: unknown argument: $1" >&2; usage ;;
  esac
done
[[ $GVISOR_PLATFORM == ptrace || $GVISOR_PLATFORM == systrap ]] || stop "--gvisor-platform must be ptrace or systrap"

# Phase list. Later tasks extend it:
#   T6: "build" between "registry" and "images" (phase_build below; needs no --repo / --pat-file).
#   T4: append "secrets flux wait" after "images" (and add them to GH_PHASES if they talk to GitHub).
PHASES=(prereq gvisor network cluster relay registry build images secrets flux wait)
GH_PHASES=" prereq secrets flux "          # phases that need --repo / --pat-file
declare -A UNTIL_LAST=([cluster]=images [flux]="${PHASES[-1]}")

if [[ -n $ONLY ]]; then
  [[ " ${PHASES[*]} " == *" $ONLY "* ]] || stop "--only: unknown phase '$ONLY' (known: ${PHASES[*]})"
  RUN=("$ONLY")
else
  UNTIL="${UNTIL:-flux}"
  [[ -n ${UNTIL_LAST[$UNTIL]:-} ]] || stop "--until must be cluster or flux"
  RUN=(); for p in "${PHASES[@]}"; do RUN+=("$p"); [[ $p == "${UNTIL_LAST[$UNTIL]}" ]] && break; done
fi
for p in "${RUN[@]}"; do
  [[ $GH_PHASES == *" $p "* ]] || continue
  [[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || stop "phase $p needs --repo OWNER/NAME"
  [[ -n $PAT_FILE ]] || stop "phase $p needs --pat-file PATH"
done
info "bootstrap" "phases: ${RUN[*]}; gVisor $GVISOR_RELEASE platform $GVISOR_PLATFORM; HR_CACHE=$HR_CACHE"

WORK="$(mktemp -d)"
CLUSTER_ACTION="none"
on_exit() {
  local rc=$? created
  rm -rf "$WORK"
  secrets_cleanup
  created="$(timeout 15 docker inspect "$HR_NODE" -f '{{.Created}}' 2>/dev/null)"
  echo "$(date -Is) rc=$rc phases=$(IFS=,; echo "${RUN[*]:-}") until=${UNTIL:-} only=${ONLY:-} cluster=$CLUSTER_ACTION node_created=${created:-none}" \
    >>"$OUT_DIR/facts/bootstrap-runs.log"
}
trap on_exit EXIT

kc() { timeout 30 kubectl --context "$HR_CONTEXT" "$@"; }
cluster_exists() { timeout 30 kind get clusters 2>/dev/null | grep -qx "$HR_CLUSTER"; }
port_free() { ! ss -Hltn "sport = :$1" | grep -q .; }
dl() { timeout 900 curl -fsSL --retry 3 --connect-timeout 20 -o "$2" "$1"; }   # tool downloads (never images)

# ---------------------------------------------------------------- prereq
install_kind() {
  local u="https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64"
  dl "$u" "$WORK/kind" && dl "$u.sha256sum" "$WORK/kind.sha256sum" || return 1
  [[ "$(cut -d' ' -f1 "$WORK/kind.sha256sum")" == "$(sha256sum "$WORK/kind" | cut -d' ' -f1)" ]] || return 1
  install -m 0755 "$WORK/kind" /usr/local/bin/kind
}
install_kubectl() {
  local u="https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl"
  dl "$u" "$WORK/kubectl" && dl "$u.sha256" "$WORK/kubectl.sha256" || return 1
  [[ "$(tr -d '[:space:]' <"$WORK/kubectl.sha256")" == "$(sha256sum "$WORK/kubectl" | cut -d' ' -f1)" ]] || return 1
  install -m 0755 "$WORK/kubectl" /usr/local/bin/kubectl
}
phase_prereq() {
  step "prereq"
  timeout 30 docker info >/dev/null 2>&1 || stop "prereq: Docker Engine is not reachable (docker info failed); start Docker Engine in the distro"
  local free; free="$(df -BG --output=avail /var/lib/docker 2>/dev/null | tail -1 | tr -dc '0-9')"
  (( ${free:-0} >= MIN_FREE_GB )) || stop "prereq: only ${free:-0} GB free under /var/lib/docker (need >= $MIN_FREE_GB GB)"
  test -r "$PAT_FILE" || stop "prereq: --pat-file $PAT_FILE is not readable"
  for f in images charts tools; do [[ -s $LOCK_DIR/$f.lock ]] || stop "prereq: bootstrap/$f.lock missing"; done
  [[ -d $HR_CACHE/oci ]] || stop "prereq: HR_CACHE=$HR_CACHE has no oci/ (run scripts/prefetch.sh first)"
  if ! cluster_exists && ! port_free "$ENTRY_PORT"; then
    stop "prereq: 127.0.0.1:$ENTRY_PORT is busy and no cluster $HR_CLUSTER owns it (ss -ltn 'sport = :$ENTRY_PORT')"
  fi
  if [[ "$(timeout 15 kind version 2>/dev/null | awk '{print $2}')" != "$KIND_VERSION" ]]; then
    info "prereq" "installing kind $KIND_VERSION (checksum verified)"; install_kind || stop "prereq: kind $KIND_VERSION install failed"
  fi
  command -v kubectl >/dev/null || { install_kubectl || stop "prereq: kubectl $KUBECTL_VERSION install failed"; }
  local pkgs=() c
  for c in socat jq zstd; do command -v "$c" >/dev/null || pkgs+=("$c"); done
  if (( ${#pkgs[@]} )); then
    timeout 600 apt-get install -y -qq "${pkgs[@]}" >>"$DETAILS" 2>&1 || stop "prereq: apt-get install ${pkgs[*]} failed"
  fi
  check "prereq: Docker Engine, >= $MIN_FREE_GB GB free (${free} GB), PAT file readable, locks + cache present" true
  check "prereq: kind $KIND_VERSION, kubectl, socat, jq installed" \
    bash -c "kind version | grep -q '$KIND_VERSION' && command -v kubectl socat jq"
  timeout 15 docker image inspect "$NODE_IMAGE" >/dev/null 2>&1 \
    && info "prereq" "node image ${NODE_IMAGE%%@*} present in docker" \
    || info "prereq" "node image $NODE_IMAGE not in docker: kind will pull it"
}

# ---------------------------------------------------------------- gvisor
gvisor_installed() {
  /usr/local/bin/runsc --version 2>/dev/null | grep -qx "runsc version $GVISOR_RELEASE" \
    && test -x /usr/local/bin/containerd-shim-runsc-v1 && test -d /usr/local/bin/gvisor-bin
}
install_gvisor() { # one release tarball (runsc, containerd-shim-runsc-v1, gvisor-bin/), sha512 verified
  local u="https://storage.googleapis.com/gvisor/releases/release/${GVISOR_RELEASE#release-}/$(uname -m)"
  ( cd "$WORK" && dl "$u/gvisor.tar.zstd" gvisor.tar.zstd && dl "$u/gvisor.tar.zstd.sha512" gvisor.tar.zstd.sha512 \
      && timeout 120 sha512sum -c gvisor.tar.zstd.sha512 ) >>"$DETAILS" 2>&1 || return 1
  timeout 300 tar --zstd -xf "$WORK/gvisor.tar.zstd" -C /usr/local/bin
}
phase_gvisor() {
  step "gvisor"
  if gvisor_installed; then info "gvisor" "runsc $GVISOR_RELEASE already installed: skipped"
  else info "gvisor" "installing $GVISOR_RELEASE"; install_gvisor >>"$DETAILS" 2>&1; fi
  check "gVisor $GVISOR_RELEASE installed (runsc, shim, gvisor-bin)" gvisor_installed || stop "gVisor install failed"
  local tmpl; tmpl="$(<"$HR_ROOT/bootstrap/runsc.toml.tmpl")"
  install -d -m 0755 "${RUNSC_TOML%/*}"
  printf '%s\n' "${tmpl//'${GVISOR_PLATFORM}'/$GVISOR_PLATFORM}" >"$WORK/runsc.toml"
  cmp -s "$WORK/runsc.toml" "$RUNSC_TOML" || install -m 0644 "$WORK/runsc.toml" "$RUNSC_TOML"
  check "runsc.toml at $RUNSC_TOML sets platform $GVISOR_PLATFORM" grep -q "platform = \"$GVISOR_PLATFORM\"" "$RUNSC_TOML"
  # docker's own runsc runtime (host-side diagnostics) uses the same platform; restart docker only when it changes
  printf '{\n  "runtimes": {\n    "runsc": {\n      "path": "/usr/local/bin/runsc",\n      "runtimeArgs": ["--platform=%s"]\n    }\n  }\n}\n' \
    "$GVISOR_PLATFORM" >"$WORK/daemon.json"
  if ! cmp -s "$WORK/daemon.json" /etc/docker/daemon.json; then
    install -D -m 0644 "$WORK/daemon.json" /etc/docker/daemon.json
    info "gvisor" "docker daemon.json changed: restarting docker"; timeout 180 systemctl restart docker
  fi
}

# ---------------------------------------------------------------- network
net_gw_ok() { timeout 20 docker network inspect kind -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' 2>/dev/null | grep -qw "$NET_GW"; }
phase_network() {
  step "network"
  timeout 20 docker network inspect kind >/dev/null 2>&1 \
    || timeout 60 docker network create kind --subnet "$NET_SUBNET" --gateway "$NET_GW" >>"$DETAILS" 2>&1
  # an existing network with another subnet is never removed here (it may carry other containers)
  check "Docker network kind has gateway $NET_GW" net_gw_ok \
    || stop "Docker network kind exists with another gateway; it is not removed automatically (check 'docker network inspect kind')"
}

# ---------------------------------------------------------------- cluster
api_ready() { kc get --raw /readyz >/dev/null 2>&1; }
phase_cluster() {
  step "cluster"
  test -f "$RUNSC_TOML" || stop "cluster: $RUNSC_TOML missing (run the gvisor phase)"
  if cluster_exists; then
    # the node container stops when the WSL VM restarts (kind's restart policy does not bring it back): start it first
    timeout 60 docker start "$HR_NODE" >/dev/null 2>&1 || true
    if ! timeout 20 docker exec "$HR_NODE" test -f /etc/containerd/runsc.toml >>"$DETAILS" 2>&1; then
      info "cluster" "existing cluster $HR_CLUSTER has no runsc.toml in its node: deleting and recreating"
      timeout 300 kind delete cluster --name "$HR_CLUSTER" >>"$DETAILS" 2>&1
    elif wait_for 120 5 api_ready; then
      # after a WSL restart the API server needs time
      CLUSTER_ACTION="reused"; info "cluster" "existing cluster $HR_CLUSTER reused (API ready after ${WAITED}s)"
    else
      info "cluster" "existing cluster $HR_CLUSTER did not come back within 120s: deleting and recreating"
      timeout 300 kind delete cluster --name "$HR_CLUSTER" >>"$DETAILS" 2>&1
    fi
  fi
  if ! cluster_exists; then
    port_free "$ENTRY_PORT" || stop "cluster: 127.0.0.1:$ENTRY_PORT is busy (shared with Windows under mirrored networking)"
    timeout 900 kind create cluster --config "$KIND_CONFIG" --wait 180s >>"$DETAILS" 2>&1
    CLUSTER_ACTION="created"
  fi
  check "kind cluster $HR_CLUSTER is up (/readyz)" api_ready || stop "cluster $HR_CLUSTER is not up (see out/bootstrap-details.log)"
}

# ---------------------------------------------------------------- relay
relay_ok() { timeout 10 curl -fsS -m 5 "http://$NET_GW:11435/api/version" 2>/dev/null | grep -q version; }
phase_relay() {
  step "relay"
  if ! cmp -s "$HR_ROOT/bootstrap/$RELAY_UNIT" "/etc/systemd/system/$RELAY_UNIT"; then
    install -m 0644 "$HR_ROOT/bootstrap/$RELAY_UNIT" "/etc/systemd/system/$RELAY_UNIT"
    timeout 60 systemctl daemon-reload
  fi
  # an older relay unit on the same port is stopped and disabled (not removed)
  if timeout 10 systemctl is-active --quiet ollama-relay 2>/dev/null; then
    info "relay" "stopping and disabling the older ollama-relay unit (holds port 11435)"
    timeout 60 systemctl disable --now ollama-relay >>"$DETAILS" 2>&1
  fi
  timeout 60 systemctl enable --now "$RELAY_UNIT" >>"$DETAILS" 2>&1
  check "model relay $NET_GW:11435 answers /api/version" wait_for 30 2 relay_ok
}

# ---------------------------------------------------------------- registry
HELM=""
helm_bin() {
  [[ -n $HELM ]] && return 0
  local n v u s
  read -r n v u s < <(lock_rows "$LOCK_DIR/tools.lock" | awk '$1=="helm"')
  sha_ok "$(tool_file "$n" "$v" "$u")" "$s" || return 1
  timeout 120 tar -xzf "$(tool_file "$n" "$v" "$u")" -C "$WORK" linux-amd64/helm && HELM="$WORK/linux-amd64/helm"
}
push_chart() { # NAME VERSION SHA
  local f; f="$(chart_file "$1" "$2")"
  chart_served "$1" "$2" && { echo "already served: $1 $2" >>"$DETAILS"; return 0; }
  sha_ok "$f" "$3" && helm_bin || return 1
  HELM_REGISTRY_CONFIG="$WORK/helm-registry.json" HELM_CACHE_HOME="$WORK/helm-cache" HELM_CONFIG_HOME="$WORK/helm-config" \
    timeout 300 "$HELM" push "$f" "oci://$HR_REG_IP:$HR_REG_PORT/charts" --plain-http >>"$DETAILS" 2>&1
  chart_served "$1" "$2"
}
phase_registry() {
  step "registry"
  local ref d tar where case_ new
  read -r ref d tar where < <(registry_row)
  [[ -n ${d:-} ]] || stop "registry: no registry:3 row in bootstrap/images.lock"
  check "registry image $ref in docker (digest ${d:7:12})" load_docker_row "$ref" "$d" "$tar" || stop "registry image not loadable from the cache"
  if timeout 20 docker inspect "$HR_REG_NAME" >/dev/null 2>&1; then
    if registry_spec_ok "$d"; then
      case_="reused (matches the spec)"; timeout 60 docker start "$HR_REG_NAME" >/dev/null 2>&1
    else
      # never remove a container we did not create: stop it, turn off its restart policy, rename it (reversible)
      new="$HR_REG_NAME-spike"; local i=1
      while timeout 20 docker inspect "$new" >/dev/null 2>&1; do new="$HR_REG_NAME-spike-$((i++))"; done
      case_="renamed: existing $HR_REG_NAME ($(timeout 20 docker inspect "$HR_REG_NAME" -f '{{.Config.Image}} {{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' 2>/dev/null)) stopped, restart=no, renamed to $new"
      timeout 60 docker stop "$HR_REG_NAME" >>"$DETAILS" 2>&1
      timeout 30 docker update --restart=no "$HR_REG_NAME" >>"$DETAILS" 2>&1
      timeout 30 docker rename "$HR_REG_NAME" "$new" >>"$DETAILS" 2>&1 || stop "registry: could not rename the existing $HR_REG_NAME"
    fi
  fi
  if ! timeout 20 docker inspect "$HR_REG_NAME" >/dev/null 2>&1; then
    timeout 120 docker run -d --restart=always --name "$HR_REG_NAME" --network kind --ip "$HR_REG_IP" "$ref" >>"$DETAILS" 2>&1
    case_="${case_:+$case_; }created new $HR_REG_NAME"
  fi
  info "registry case" "$case_"
  echo "$(date -Is) $case_" >>"$OUT_DIR/facts/registry-case.log"
  check "$HR_REG_NAME runs $ref on network kind at $HR_REG_IP" registry_spec_ok "$d"
  check "$HR_REG_NAME answers $HR_REG_URL/v2/" wait_for 30 2 registry_answers || return 0
  local n v s src
  while read -r n v s src _ <&3; do
    if [[ ! -s $(chart_file "$n" "$v") ]]; then info "registry" "chart $n $v not in the cache: not pushed"; continue; fi
    check "chart $n $v served at oci://$HR_REG_IP:$HR_REG_PORT/charts" push_chart "$n" "$v" "$s"
  done 3< <(lock_rows "$LOCK_DIR/charts.lock")
}

# ---------------------------------------------------------------- build (T6)
# phase build: build images/relay and images/pr-bridge offline, tag them localhost/<x>:<src12> (src12 from
# scripts/lib/image-tags.sh), load them into the kind node, then refuse a mismatch with the tags in the Git
# manifests (T7). The base is pinned by digest; phase_build loads it from the cache itself (its images.lock
# row, same helper as phase_images; skipped when docker already has it), so "--only build" works on a fresh
# host. Nothing is pulled.
HR_BUILD_BASE='python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e'
phase_build() {
  step "[build] local images relay + pr-bridge"
  source "$HR_ROOT/scripts/lib/image-tags.sh"
  local x repo tag ref g gr br bad=0 bref bd btar bwhere
  local -A built=()
  check "hr_up: node $HR_NODE running and API ready (for kind load)" hr_up || stop "build: cluster not up"
  read -r bref bd btar bwhere < <(lock_rows "$LOCK_DIR/images.lock" |
                                   awk '$1 == "docker.io/library/python:3.13-alpine" { print; exit }')
  [[ -n ${bd:-} && $HR_BUILD_BASE == *"@$bd" ]] || stop "build: python base row in images.lock missing or != $HR_BUILD_BASE"
  check "base in docker: $bref (digest ${bd:7:12})" load_docker_row "$bref" "$bd" "$btar" ||
    stop "build: base $bref not loadable from the cache ($btar)"
  timeout 30 docker image inspect "$HR_BUILD_BASE" >/dev/null 2>&1 ||
    stop "build: base $HR_BUILD_BASE not in docker after the cache load (no pull at build time)"
  for x in "${HR_IMAGES[@]}"; do
    repo="$(hr_image_repo "$x")" && tag="$(hr_image_tag "$x")" || stop "build: no source tag for images/$x"
    ref="$repo:$tag"
    check "docker build $ref (offline)" timeout 600 docker build --pull=false --network none -t "$ref" "$HR_ROOT/images/$x" ||
      stop "build: docker build $ref failed (see out/$HR_NAME-details.log)"
    check "kind load $ref" timeout 600 kind load docker-image --name "$HR_CLUSTER" "$ref" ||
      stop "build: kind load $ref failed"
    built["$repo"]="$ref"
  done
  # Tags in Git (T7 manifests). Skipped with INFO while no manifest carries a localhost/ image yet.
  mapfile -t gr < <(grep -rhoE 'localhost/(hermes-relay|pr-bridge):[A-Za-z0-9._-]+' \
                      "$HR_ROOT/apps" "$HR_ROOT/clusters" 2>/dev/null | LC_ALL=C sort -u)
  if (( ${#gr[@]} == 0 )); then
    info "build" "no T7 manifest with a localhost/ image tag yet: Git tag check skipped"
  else
    for g in "${gr[@]}"; do
      br="${built[${g%%:*}]:-}"
      if [[ $g != "$br" ]]; then
        echo "FAIL: image tag in Git ($g) != built (${br:-none})" | tee -a "$RESULTS"; bad=1
      fi
    done
    (( bad )) && { summary; exit 1; }
    info "build" "Git manifests carry the built tags (${gr[*]})"
  fi
  info "build" "loaded ${built[*]}"
}

# ---------------------------------------------------------------- images
phase_images() {
  step "images (offline, from $HR_CACHE)"
  local ref d tar where hermes=""
  while read -r ref d tar where _ <&3; do
    if [[ $ref == "$HR_HERMES_REF" ]]; then hermes="$ref $d $tar"; continue; fi
    case "$where" in
      where=docker) check "image in docker: $ref" load_docker_row "$ref" "$d" "$tar" ;;
      where=node)   check "image on node: $ref" load_node_tar "$ref" "$d" "$tar" ;;
      *)            _rec FAIL "images.lock row with unknown where: $ref $where" ;;
    esac
  done 3< <(lock_rows "$LOCK_DIR/images.lock")
  if [[ -n $hermes ]]; then
    read -r ref d tar <<<"$hermes"
    check "Hermes on node as $ref and $HR_HERMES_PINNED (digest ${d:7:12})" load_hermes "$ref" "$d" "$tar"
  fi
}

# ---------------------------------------------------------------- secrets (scripts/lib/secrets.sh)
phase_secrets() {
  step "secrets (age key, .sops.yaml, secrets/*.sops.yaml)"
  secrets_run
}

# ---------------------------------------------------------------- flux
GOTK_DIR="$HR_ROOT/clusters/local/flux-system"
UPSTREAM_URL="https://github.com/ZliaShnur/hermes-reviewer"
flux_repo_rewrite() { # fork: point the GitRepository (and GITHUB_REPO of app-review, once it exists) at --repo
  local url="https://github.com/$REPO" f="$HR_ROOT/clusters/local/apps.yaml"
  if ! grep -qx "  url: $url" "$GOTK_DIR/gotk-sync.yaml"; then
    sed -i -E "s|^  url: https://github.com/.*$|  url: $url|" "$GOTK_DIR/gotk-sync.yaml"
    info "flux" "gotk-sync.yaml url rewritten to $url"
  fi
  if [[ -f $f ]] && grep -qE '^ +GITHUB_REPO: ' "$f" && ! grep -qE "^ +GITHUB_REPO: \"?$REPO\"?\$" "$f"; then
    sed -i -E "s|^( +GITHUB_REPO: ).*$|\1$REPO|" "$f"; info "flux" "apps.yaml GITHUB_REPO rewritten to $REPO"
  fi
  grep -qx "  url: $url" "$GOTK_DIR/gotk-sync.yaml"
}
flux_components_apply() {
  timeout 300 kubectl --context "$HR_CONTEXT" apply --server-side --force-conflicts -f "$GOTK_DIR/gotk-components.yaml"
}
flux_rollout() {
  local d
  for d in source-controller kustomize-controller helm-controller; do
    timeout 320 kubectl --context "$HR_CONTEXT" -n flux-system rollout status "deploy/$d" --timeout=300s || return 1
  done
}
sops_age_apply() { # the private key goes from the file through a pipe into the cluster; never into Git or a log
  timeout 30 kubectl --context "$HR_CONTEXT" -n flux-system create secret generic sops-age \
      --from-file=age.agekey="$AGE_KEY" --dry-run=client -o yaml 2>/dev/null \
    | timeout 30 kubectl --context "$HR_CONTEXT" apply -f - 2>&1 | grep -v -i 'age-secret'
  [[ ${PIPESTATUS[0]} == 0 && ${PIPESTATUS[1]} == 0 ]]
}
flux_sync_apply() { kc apply -f "$GOTK_DIR/gotk-sync.yaml"; }
phase_flux() {
  step "flux (Flux v2.10.2: source, kustomize, helm controllers)"
  check "hr_up: cluster reachable before Flux" hr_up || stop "flux: cluster $HR_CLUSTER is not up"
  [[ -s $AGE_KEY ]] || stop "flux: $AGE_KEY missing (run the secrets phase)"
  check "gotk-sync.yaml points at https://github.com/$REPO" flux_repo_rewrite
  check "Flux components applied (server-side)" flux_components_apply || stop "flux: components not applied"
  check "Flux controllers rolled out" flux_rollout || stop "flux: controllers not ready"
  check "Secret flux-system/sops-age created from the age key" sops_age_apply || stop "flux: sops-age"
  check "GitRepository + Kustomization flux-system applied" flux_sync_apply
  if [[ -n "$(timeout 30 git -c safe.directory="$HR_ROOT" -C "$HR_ROOT" status --porcelain -- secrets .sops.yaml clusters 2>/dev/null)" ]]; then
    echo "NEXT: git add secrets .sops.yaml clusters && git commit && git push, bootstrap waits"
    info "flux" "NEXT: git add secrets .sops.yaml clusters && git commit && git push, bootstrap waits"
  fi
}

# ---------------------------------------------------------------- wait
# Flux Kustomization docs in clusters/local/*.yaml (not the kustomize.config.k8s.io resource list there);
# ks_pending adds 1 for flux-system itself
ks_expected() { cat "$HR_ROOT"/clusters/local/*.yaml 2>/dev/null | grep -c '^apiVersion: kustomize\.toolkit\.fluxcd\.io/'; }
ks_pending() { # prints the Kustomizations not yet Ready; 0 when all expected ones exist and are Ready
  local rows want have pend
  rows="$(kc -n flux-system get kustomizations.kustomize.toolkit.fluxcd.io \
          -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null)"
  want=$(( $(ks_expected) + 1 )); have="$(grep -c . <<<"$rows")"
  pend="$(grep -v '=True$' <<<"$rows" | cut -d= -f1 | tr '\n' ' ')"
  (( have < want )) && pend="${pend}(only $have of $want Kustomizations exist)"
  echo "$pend"; [[ -z ${pend// /} ]]
}
phase_wait() {
  step "wait (all Flux Kustomizations Ready, <= 20 min)"
  local t0=$SECONDS pend last=""
  while :; do
    pend="$(ks_pending)" && break
    (( SECONDS - t0 >= 1200 )) && break
    [[ $pend != "$last" ]] && { echo "waiting for: $pend ($((SECONDS - t0))s)"; last="$pend"; }
    sleep 15
  done
  if [[ -z ${pend// /} ]]; then _rec PASS "all Flux Kustomizations Ready after $((SECONDS - t0))s"
  else info "wait" "still pending after $((SECONDS - t0))s: $pend"; _rec FAIL "all Flux Kustomizations Ready within 20 min"; fi
}

for p in "${RUN[@]}"; do "phase_$p"; done
if [[ " ${RUN[*]} " == *" images "* ]]; then
  HR_PROBE_REQUIRED=1   # phase images loaded the probe image: the pod lookup must run now
  check "hr_up: API, CoreDNS and kubernetes.default lookup from a probe pod within 180s" hr_up
  HR_PROBE_REQUIRED=0
fi
summary
[[ "$(_fails)" == 0 ]]
