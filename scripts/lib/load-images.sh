# Offline artifact load (source after common.sh and locks.sh): bootstrap/images.lock rows from $HR_CACHE into the
# docker engine (where=docker) or the kind node's containerd (where=node), and the local chart registry helpers.
# Nothing here pulls from the internet. Every docker / ctr / curl call carries its own timeout.
HR_HERMES_REF="docker.io/nousresearch/hermes-agent:stable"
HR_HERMES_DIGEST="sha256:b0e5bdb038494622edd69233e3878742acd71a76627f5af0539528a54511b650"
HR_HERMES_PINNED="docker.io/nousresearch/hermes-agent:pinned-b0e5bdb03849"
HR_CLUSTER="${HR_CLUSTER:-hermes}"
HR_REG_NAME="${HR_REG_NAME:-kind-registry}"
HR_REG_IP="${HR_REG_IP:-172.30.255.250}"
HR_REG_PORT="${HR_REG_PORT:-5000}"
HR_REG_URL="http://$HR_REG_IP:$HR_REG_PORT"

# node_digest REF : digest of REF in the node's containerd (namespace k8s.io), empty when absent
node_digest() {
  timeout 60 docker exec "$HR_NODE" ctr -n k8s.io images ls "name==$1" 2>/dev/null | awk 'NR > 1 { print $3; exit }'
}
node_has() { [[ "$(node_digest "$1")" == "$2" ]]; }

# docker_id REF : image id in the docker engine (containerd image store: the id is the top-level manifest digest)
docker_id() { timeout 30 docker image inspect "$1" -f '{{.Id}}' 2>/dev/null; }

_tar_image_name() { # TARFILE : io.containerd.image.name of the first index.json entry
  timeout 600 tar -xOf "$1" index.json 2>/dev/null | jq -r '.manifests[0].annotations["io.containerd.image.name"] // empty' 2>/dev/null
}

# load_node_tar REF DIGEST TARFILE : import an OCI tar into the node and make sure REF points at DIGEST
load_node_tar() {
  local t="$HR_CACHE/$3" name
  if node_has "$1" "$2"; then echo "already on node: $1" >>"$DETAILS"; return 0; fi
  [[ -s $t ]] || { echo "missing in cache: $t" >>"$DETAILS"; return 1; }
  timeout 1800 docker exec -i "$HR_NODE" ctr -n k8s.io images import --platform linux/amd64 --digests \
    --snapshotter=overlayfs - <"$t" >>"$DETAILS" 2>&1 || return 1
  name="$(_tar_image_name "$t")"
  if [[ -n $name && $name != "$1" ]]; then
    timeout 60 docker exec "$HR_NODE" ctr -n k8s.io images tag --force "$name" "$1" >>"$DETAILS" 2>&1 || return 1
  fi
  node_has "$1" "$2"
}

# load_docker_row REF DIGEST TARFILE : the docker engine has REF -> DIGEST (docker load from the cache when missing)
load_docker_row() {
  local repo="${1%@*}" out name
  [[ ${repo##*/} == *:* ]] && repo="${repo%:*}"
  if ! docker_has "$1" "$2"; then
    [[ -s $HR_CACHE/$3 ]] || { echo "missing in cache: $HR_CACHE/$3" >>"$DETAILS"; return 1; }
    out="$(timeout 1800 docker load -i "$HR_CACHE/$3" 2>&1)"; echo "$out" >>"$DETAILS"
    docker_has "$1" "$2" || return 1
  fi
  [[ "$(docker_id "$1")" == "$2" ]] || timeout 30 docker tag "$repo@$2" "$1" >>"$DETAILS" 2>&1
  [[ "$(docker_id "$1")" == "$2" ]]
}

# hermes_pinned_docker : the pinned tag exists in docker and its RepoDigests carry the Hermes digest
hermes_pinned_docker() {
  timeout 30 docker image inspect "$HR_HERMES_PINNED" -f '{{join .RepoDigests " "}}' 2>/dev/null | grep -qF "@$HR_HERMES_DIGEST"
}

# load_hermes REF DIGEST TARFILE : docker gate (RepoDigests), docker tag to the pinned tag, kind load both tags.
# Fallback when the node digest differs after kind load: import the cache tar (index.json carries the digest) + ctr tag.
load_hermes() {
  load_docker_row "$1" "$2" "$3" || return 1
  timeout 30 docker image inspect "$1" -f '{{join .RepoDigests " "}}' | grep -qF "@$HR_HERMES_DIGEST" \
    || { echo "Hermes RepoDigests lack $HR_HERMES_DIGEST: not tagging" >>"$DETAILS"; return 1; }
  hermes_pinned_docker || timeout 30 docker tag "$1" "$HR_HERMES_PINNED" >>"$DETAILS" 2>&1 || return 1
  hermes_pinned_docker || return 1
  if node_has "$1" "$2" && node_has "$HR_HERMES_PINNED" "$2"; then echo "Hermes already on node" >>"$DETAILS"; return 0; fi
  timeout 1800 kind load docker-image --name "$HR_CLUSTER" "$1" "$HR_HERMES_PINNED" >>"$DETAILS" 2>&1
  if ! { node_has "$1" "$2" && node_has "$HR_HERMES_PINNED" "$2"; }; then
    echo "node digest after kind load: $(node_digest "$1") / $(node_digest "$HR_HERMES_PINNED"); importing the cache tar" >>"$DETAILS"
    load_node_tar "$1" "$2" "$3" || return 1
    timeout 60 docker exec "$HR_NODE" ctr -n k8s.io images tag --force "$1" "$HR_HERMES_PINNED" >>"$DETAILS" 2>&1 || return 1
  fi
  node_has "$1" "$2" && node_has "$HR_HERMES_PINNED" "$2"
}

# --- local chart registry ---
registry_row() { lock_rows "$LOCK_DIR/images.lock" | awk '$1 ~ /\/registry:3$/ { print; exit }'; }
# registry_spec_ok DIGEST : kind-registry runs the locked registry image on network kind at $HR_REG_IP
registry_spec_ok() {
  [[ "$(timeout 20 docker inspect "$HR_REG_NAME" \
        -f '{{.Image}}|{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' 2>/dev/null)" == "$1|$HR_REG_IP" ]]
}
registry_answers() { timeout 10 curl -fsS -m 5 -o /dev/null "$HR_REG_URL/v2/"; }
# chart_served NAME VERSION : oci://$HR_REG_IP:$HR_REG_PORT/charts/NAME has tag VERSION
chart_served() { timeout 15 curl -fsS -m 10 "$HR_REG_URL/v2/charts/$1/tags/list" 2>/dev/null | grep -qF "\"$2\""; }
