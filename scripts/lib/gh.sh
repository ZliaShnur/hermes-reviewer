# gh.sh - GitHub REST helpers (ported from spikes/05-workflow/gh-lib.sh). Sourced; bash + curl + jq.
# Inputs: GH_PAT_FILE (from --pat-file, else HR_PAT_FILE) = fine-grained PAT, token only; GH_REPO (from --repo) = owner/name.
# The token is read ONLY to build a 0600 header file in /dev/shm/hermes-reviewer (tmpfs), used as `curl -H @file`.
# It is never echoed, never on a command line, never in a log or out/. Callers: `trap gh_cleanup EXIT` and
# `trap 'exit 130' INT TERM HUP` so the header file is deleted on every exit. Never run under `set -x`.
# Call gh_api in the CURRENT shell (not inside $(...)): it sets GH_CODE and writes the body to the file $GH_OUT.
# Write guard (defence in depth): GH_READONLY=1 refuses every non-GET. Otherwise only these writes pass, and only
# for a branch under one of GH_BRANCH_PREFIXES (sample/, e2e/): POST /repos/R/git/refs (ref refs/heads/<prefix>...),
# PUT /repos/R/contents/<path> (body .branch <prefix>...), POST /repos/R/pulls (body .head <prefix>...).
# Label writes (G8), label no-check only: POST /repos/R/issues/<n>/labels (body exactly {"labels":["no-check"]}) and
# DELETE /repos/R/issues/<n>/labels/no-check, <n> digits only, and only when GET /repos/R/pulls/<n> shows an OPEN PR
# whose head is a <prefix> branch of GH_REPO itself. Creating the repo label POST /repos/R/labels (body name no-check
# only) needs the opt-in GH_ALLOW_LABEL_CREATE=1. One more write, only when the caller sets
# GH_ALLOW_SPIKE05_DELETE=1 (scripts/cleanup-github.sh only): DELETE /repos/R/git/refs/heads/spike05/<name>, <name>
# matching ^[A-Za-z0-9._-]+$ (no '/', no '..', no query). Every other DELETE is refused. No PATCH, no merge, ever.
GH_PAT_FILE="${GH_PAT_FILE:-${HR_PAT_FILE:-}}"
GH_REPO="${GH_REPO:-}"
GH_API="https://api.github.com"
GH_BRANCH_PREFIX="sample/"
GH_BRANCH_PREFIXES=("sample/" "e2e/")
GH_SKIP_LABEL_NAME="no-check"
GH_TMP_DIR="/dev/shm/hermes-reviewer"
GH_READONLY="${GH_READONLY:-0}"
GH_ALLOW_SPIKE05_DELETE="${GH_ALLOW_SPIKE05_DELETE:-0}"
GH_ALLOW_LABEL_CREATE="${GH_ALLOW_LABEL_CREATE:-0}"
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

# _gh_branch_ok NAME -> 0 when NAME starts with one of GH_BRANCH_PREFIXES and is longer than it
_gh_branch_ok() {
  local n="$1" x
  for x in "${GH_BRANCH_PREFIXES[@]}"; do [[ $n == "$x"?* ]] && return 0; done
  return 1
}
# _gh_jbranch FIELD BODY -> 0 when .FIELD of the JSON body is a string accepted by _gh_branch_ok (FIELD ref: refs/heads/ stripped)
_gh_jbranch() {
  local f="$1" b="$2" v
  v="$(jq -er --arg f "$f" '.[$f] | if type=="string" then . else error("x") end' <<<"$b" 2>/dev/null)" || return 1
  [[ $f == ref ]] && { [[ $v == refs/heads/* ]] || return 1; v="${v#refs/heads/}"; }
  _gh_branch_ok "$v"
}
# _gh_pr_label_target_ok N -> 0 only when GET /repos/R/pulls/N is an open PR whose head is a prefix branch of GH_REPO.
# Uses its own body file so the caller's $GH_OUT is not touched.
_gh_pr_label_target_ok() {
  local n="$1" f code ref repo state
  [[ $n =~ ^[0-9]{1,7}$ ]] || return 1
  gh_setup || return 1
  f="$(umask 077 && mktemp "$GH_TMP_DIR/gh-pr.XXXXXX")" || return 1
  code="$(timeout 70 curl -sS -m 60 --proto '=https' -o "$f" -w '%{http_code}' -H @"$GH_HDR" \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' -H 'User-Agent: hermes-reviewer-scripts' \
    "$GH_API/repos/$GH_REPO/pulls/$n" </dev/null 2>/dev/null)"
  state="$(jq -r '.state // ""' "$f" 2>/dev/null)"; ref="$(jq -r '.head.ref // ""' "$f" 2>/dev/null)"
  repo="$(jq -r '.head.repo.full_name // ""' "$f" 2>/dev/null)"; rm -f "$f"
  [[ $code == 200 && $state == open && $repo == "$GH_REPO" ]] && _gh_branch_ok "$ref"
}

# _gh_write_ok METHOD PATH BODY -> 0 only for the allowed prefix-branch writes, the no-check label writes and the
# opt-in spike05/ delete (see header)
_gh_write_ok() {
  local m="$1" p="$2" b="$3" r="/repos/$GH_REPO" n
  [[ $GH_READONLY == 1 ]] && { echo "gh.sh: GH_READONLY=1 refuses $m" >&2; return 1; }
  case "$m $p" in
    "POST $r/git/refs")
      _gh_jbranch ref "$b" ;;
    "PUT $r/contents/"*)
      [[ $p != *'?'* && $p != *'..'* ]] && _gh_jbranch branch "$b" ;;
    "POST $r/pulls")
      _gh_jbranch head "$b" ;;
    "POST $r/issues/"*"/labels")
      n="${p#"$r/issues/"}"; n="${n%/labels}"
      jq -e --arg l "$GH_SKIP_LABEL_NAME" '(keys == ["labels"]) and (.labels == [$l])' <<<"$b" >/dev/null 2>&1 &&
      _gh_pr_label_target_ok "$n" ;;
    "DELETE $r/issues/"*"/labels/$GH_SKIP_LABEL_NAME")
      n="${p#"$r/issues/"}"; n="${n%"/labels/$GH_SKIP_LABEL_NAME"}"
      [[ -z $b ]] && _gh_pr_label_target_ok "$n" ;;
    "POST $r/labels")
      [[ $GH_ALLOW_LABEL_CREATE == 1 ]] &&
      jq -e --arg l "$GH_SKIP_LABEL_NAME" '(.name == $l) and ((keys - ["name","color","description"]) == [])' <<<"$b" >/dev/null 2>&1 ;;
    "DELETE $r/git/refs/heads/spike05/"*)
      [[ $GH_ALLOW_SPIKE05_DELETE == 1 && -z $b && ${p#"$r/git/refs/heads/spike05/"} =~ ^[A-Za-z0-9._-]+$ &&
         ${p#"$r/git/refs/heads/spike05/"} != *..* ]] ;;
    *) false ;;
  esac || { echo "gh.sh: write refused: $m $p (only sample/ or e2e/ branch, file and PR creation, the no-check label writes, and the opt-in spike05/ branch delete)" >&2; return 1; }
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
