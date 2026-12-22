# gh.sh - GitHub REST helpers (ported from spikes/05-workflow/gh-lib.sh). Sourced; bash + curl + jq.
# Inputs: GH_PAT_FILE (from --pat-file, else HR_PAT_FILE) = fine-grained PAT, token only; GH_REPO (from --repo) = owner/name.
# The token is read ONLY to build a 0600 header file in /dev/shm/hermes-reviewer (tmpfs), used as `curl -H @file`.
# It is never echoed, never on a command line, never in a log or out/. Callers: `trap gh_cleanup EXIT` and
# `trap 'exit 130' INT TERM HUP` so the header file is deleted on every exit. Never run under `set -x`.
# Call gh_api in the CURRENT shell (not inside $(...)): it sets GH_CODE and writes the body to the file $GH_OUT.
# Write guard (defence in depth): GH_READONLY=1 refuses every non-GET. Otherwise only these writes pass, and only
# for a branch under GH_BRANCH_PREFIX: POST /repos/R/git/refs (ref refs/heads/sample/...), PUT /repos/R/contents/<path>
# (body .branch sample/...), POST /repos/R/pulls (body .head sample/...). One more write, only when the caller sets
# GH_ALLOW_SPIKE05_DELETE=1 (scripts/cleanup-github.sh only): DELETE /repos/R/git/refs/heads/spike05/<name>, <name>
# matching ^[A-Za-z0-9._-]+$ (no '/', no '..', no query). Every other DELETE is refused. No PATCH, no merge, ever.
GH_PAT_FILE="${GH_PAT_FILE:-${HR_PAT_FILE:-}}"
GH_REPO="${GH_REPO:-}"
GH_API="https://api.github.com"
GH_BRANCH_PREFIX="sample/"
GH_TMP_DIR="/dev/shm/hermes-reviewer"
GH_READONLY="${GH_READONLY:-0}"
GH_ALLOW_SPIKE05_DELETE="${GH_ALLOW_SPIKE05_DELETE:-0}"
GH_HDR=""; GH_OUT=""; GH_CODE=""

gh_inputs_ok() { # -> 0 when the token file is readable and non-empty and GH_REPO is owner/name; prints a reason otherwise
  [[ -n $GH_PAT_FILE ]] || { echo "no token file: pass --pat-file PATH or set HR_PAT_FILE"; return 1; }
  [[ -r $GH_PAT_FILE && -s $GH_PAT_FILE ]] || { echo "token file missing, unreadable or empty (fine-grained PAT, token only)"; return 1; }
  [[ $GH_REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "repo must be owner/name, got '$GH_REPO'"; return 1; }
}

gh_setup() { # header file + body file, once per shell; removed by gh_cleanup. Fails closed when /dev/shm is missing.
  [[ -n $GH_HDR && -s $GH_HDR ]] && return 0
  [[ -d /dev/shm ]] || { echo "gh.sh: /dev/shm missing; refusing to write the token header to disk" >&2; return 1; }
  (umask 077 && mkdir -p "$GH_TMP_DIR") && chmod 700 "$GH_TMP_DIR" || return 1
  find "$GH_TMP_DIR" -maxdepth 1 -type f -name 'gh-*' -mmin +180 -delete 2>/dev/null   # leftovers of a SIGKILLed run
  GH_HDR="$(umask 077 && mktemp "$GH_TMP_DIR/gh-hdr.XXXXXX")" || return 1
  GH_OUT="$(umask 077 && mktemp "$GH_TMP_DIR/gh-out.XXXXXX")" || return 1
  { printf 'Authorization: Bearer '; tr -d '\r\n' <"$GH_PAT_FILE"; printf '\n'; } >"$GH_HDR"
}
gh_cleanup() { rm -f "${GH_HDR:-/nonexistent}" "${GH_OUT:-/nonexistent}"; GH_HDR=""; GH_OUT=""; }

# _gh_write_ok METHOD PATH BODY -> 0 only for the three allowed sample/ writes and the opt-in spike05/ delete (see header)
_gh_write_ok() {
  local m="$1" p="$2" b="$3" r="/repos/$GH_REPO"
  [[ $GH_READONLY == 1 ]] && { echo "gh.sh: GH_READONLY=1 refuses $m" >&2; return 1; }
  case "$m $p" in
    "POST $r/git/refs")
      jq -e --arg x "refs/heads/$GH_BRANCH_PREFIX" '(.ref|type=="string") and (.ref|startswith($x)) and (.ref|length > ($x|length))' <<<"$b" >/dev/null 2>&1 ;;
    "PUT $r/contents/"*)
      [[ $p != *'?'* && $p != *'..'* ]] &&
      jq -e --arg x "$GH_BRANCH_PREFIX" '(.branch|type=="string") and (.branch|startswith($x)) and (.branch|length > ($x|length))' <<<"$b" >/dev/null 2>&1 ;;
    "POST $r/pulls")
      jq -e --arg x "$GH_BRANCH_PREFIX" '(.head|type=="string") and (.head|startswith($x)) and (.head|length > ($x|length))' <<<"$b" >/dev/null 2>&1 ;;
    "DELETE $r/git/refs/heads/spike05/"*)
      [[ $GH_ALLOW_SPIKE05_DELETE == 1 && -z $b && ${p#"$r/git/refs/heads/spike05/"} =~ ^[A-Za-z0-9._-]+$ &&
         ${p#"$r/git/refs/heads/spike05/"} != *..* ]] ;;
    *) false ;;
  esac || { echo "gh.sh: write refused: $m $p (only sample/ branch, file and PR creation, and the opt-in spike05/ branch delete)" >&2; return 1; }
}

# gh_api METHOD PATH [JSON_BODY] : body -> $GH_OUT, HTTP code -> $GH_CODE; returns 0 on 2xx. Never prints headers.
# Hard limits: timeout 70 s around curl -m 60; no redirects followed; https only.
gh_api() {
  local m="$1" p="$2" body="${3:-}"
  GH_CODE="000"
  [[ $p == /* ]] || { echo "gh.sh: path must start with /" >&2; return 1; }
  if [[ $m != GET ]]; then _gh_write_ok "$m" "$p" "$body" || return 1; fi
  gh_setup || return 1
  if [[ -n $body ]]; then
    GH_CODE="$(printf '%s' "$body" | timeout 70 curl -sS -m 60 --proto '=https' -o "$GH_OUT" -w '%{http_code}' -X "$m" \
      -H @"$GH_HDR" -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H 'User-Agent: hermes-reviewer-scripts' -H 'Content-Type: application/json' --data-binary @- "$GH_API$p" 2>/dev/null)"
  else
    GH_CODE="$(timeout 70 curl -sS -m 60 --proto '=https' -o "$GH_OUT" -w '%{http_code}' -X "$m" \
      -H @"$GH_HDR" -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H 'User-Agent: hermes-reviewer-scripts' "$GH_API$p" </dev/null 2>/dev/null)"
  fi
  GH_CODE="${GH_CODE:-000}"
  [[ $GH_CODE == 2* ]]
}
