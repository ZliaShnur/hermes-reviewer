# Lock-file helpers shared by scripts/prefetch.sh and tests/check-prefetch.sh (source after common.sh).
#   bootstrap/images.lock : ref digest tarfile where=node|docker   (tarfile relative to $HR_CACHE)
#   bootstrap/charts.lock : name version sha256 source             (file $HR_CACHE/charts/<name>-<version>.tgz)
#   bootstrap/tools.lock  : name version url sha256                (file $HR_CACHE/tools/<basename of url>,
#                                                                   prefixed <name>-<version>- if the basename has no version)
# Lines starting with # and empty lines are ignored.
LOCK_DIR="$HR_ROOT/bootstrap"

lock_rows() { [[ -f $1 ]] && grep -vE '^[[:space:]]*(#|$)' "$1"; }
is_envoy() { [[ $1 == *envoy* ]]; }

sha_ok() { [[ -s $1 ]] && [[ "$(timeout 300 sha256sum "$1" | cut -d' ' -f1)" == "${2#sha256:}" ]]; }

tool_file() { # NAME VERSION URL
  local b="${3##*/}" v="${2#v}"
  if [[ $b == *"$v"* ]]; then echo "$HR_CACHE/tools/$b"; else echo "$HR_CACHE/tools/$1-$2-$b"; fi
}
chart_file() { echo "$HR_CACHE/charts/$1-$2.tgz"; }

# image_tar_ok TARFILE DIGEST : the tar is an image archive (index.json or manifest.json) that records DIGEST,
# in index.json when the tar has one (OCI layout from fetch-oci.py or ctr export: that check is final),
# otherwise in its file name (manifest.json-only docker save archives).
image_tar_ok() {
  local t="$HR_CACHE/$1" d="$2" list
  [[ -s $t ]] || return 1
  list="$(timeout 600 tar -tf "$t" 2>/dev/null)" || return 1
  grep -qxE '(\./)?(index|manifest)\.json' <<<"$list" || return 1
  if grep -qxE '(\./)?index\.json' <<<"$list"; then
    timeout 600 tar -xOf "$t" --wildcards '*index.json' 2>/dev/null | grep -qF "$d"; return
  fi
  [[ ${t##*/} == *"${d:7:12}"* ]]
}

# docker_has REF DIGEST : the local docker engine has REF with RepoDigest DIGEST
docker_has() {
  local repo="${1%@*}"
  [[ ${repo##*/} == *:* ]] && repo="${repo%:*}"
  timeout 30 docker image inspect "$repo@$2" >/dev/null 2>&1
}

# image_ok REF DIGEST TARFILE WHERE
image_ok() {
  image_tar_ok "$3" "$2" && return 0
  [[ $4 == where=docker ]] && docker_has "$1" "$2"
}
