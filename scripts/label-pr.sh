#!/usr/bin/env bash
# label-pr.sh --repo OWNER/NAME --pat-file PATH (--ensure | --add N | --remove N)
# G8: the opt-out label writes for scripts/verify.sh stage [7]. GitHub REST only, through scripts/lib/gh.sh, label no-check only.
#   --ensure    GET /repos/R/labels/no-check; when 404: ONE POST /repos/R/labels (name no-check), opt-in GH_ALLOW_LABEL_CREATE=1,
#               never retried. Exit 3 when GitHub refuses: a person creates the label on the repo's Issues > Labels page.
#   --add N     POST /repos/R/issues/N/labels {"labels":["no-check"]}
#   --remove N  DELETE /repos/R/issues/N/labels/no-check
#   (gh.sh allows the two PR label writes only for an OPEN PR of R whose head is a sample/ or e2e/ branch)
# Output (stdout): LABEL=<exists|created|create_http_NNN> or PR=N LABELS=<json names>. Errors on stderr, exit 1.
# Token: read only by gh.sh into a 0600 header file in /dev/shm/hermes-reviewer, deleted on every exit. No set -x.
set -u
set +x
export GIT_TERMINAL_PROMPT=0
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "label-pr: $*" >&2; exit 1; }

REPO_ARG=""; PAT_ARG=""; MODE=""; N=""
while (( $# )); do
  case "$1" in
    --repo) REPO_ARG="${2:-}"; shift 2 || die "--repo needs OWNER/NAME" ;;
    --pat-file) PAT_ARG="${2:-}"; shift 2 || die "--pat-file needs a path" ;;
    --ensure) MODE=ensure; shift ;;
    --add|--remove) MODE="${1#--}"; N="${2:-}"; [[ $N =~ ^[0-9]{1,7}$ ]] || die "$1 needs a PR number"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown argument '$1' (usage: --repo OWNER/NAME --pat-file PATH (--ensure | --add N | --remove N))" ;;
  esac
done
[[ -n $MODE ]] || die "usage: --repo OWNER/NAME --pat-file PATH (--ensure | --add N | --remove N)"
GH_REPO="$REPO_ARG"
GH_PAT_FILE="${PAT_ARG:-${HR_PAT_FILE:-}}"
GH_READONLY=0
# shellcheck source=lib/gh.sh
source "$HERE/lib/gh.sh"
trap gh_cleanup EXIT
trap 'exit 130' INT TERM HUP
for t in curl jq timeout; do command -v "$t" >/dev/null || die "$t missing"; done
msg="$(gh_inputs_ok)" || die "$msg"
gh_setup || die "could not create the token header file in $GH_TMP_DIR"
L="$GH_SKIP_LABEL_NAME"
names_of() { gh_api GET "/repos/$GH_REPO/issues/$1/labels?per_page=100" || { echo "http_$GH_CODE"; return 1; }; jq -c '[.[].name]' "$GH_OUT"; }

case "$MODE" in
  ensure)
    if gh_api GET "/repos/$GH_REPO/labels/$L"; then echo "LABEL=exists"; exit 0; fi
    [[ $GH_CODE == 404 ]] || die "GET label $L: HTTP $GH_CODE"
    GH_ALLOW_LABEL_CREATE=1
    if gh_api POST "/repos/$GH_REPO/labels" "$(jq -nc --arg n "$L" '{name:$n, color:"bfbfbf", description:"Hermes review bot: do not review this PR"}')"; then
      GH_ALLOW_LABEL_CREATE=0; echo "LABEL=created"; exit 0
    fi
    GH_ALLOW_LABEL_CREATE=0
    echo "LABEL=create_http_$GH_CODE"
    [[ $GH_CODE == 000 ]] && die "no answer from GitHub on the label create (not retried; re-run --ensure to see if it exists)"
    exit 3 ;;
  add)
    gh_api POST "/repos/$GH_REPO/issues/$N/labels" "$(jq -nc --arg l "$L" '{labels:[$l]}')" \
      || die "add $L to PR $N: HTTP $GH_CODE (gh.sh allows only an open sample/ or e2e/ PR of $GH_REPO)"
    echo "PR=$N LABELS=$(names_of "$N")" ;;
  remove)
    gh_api DELETE "/repos/$GH_REPO/issues/$N/labels/$L" \
      || die "remove $L from PR $N: HTTP $GH_CODE (gh.sh allows only an open sample/ or e2e/ PR of $GH_REPO)"
    echo "PR=$N LABELS=$(names_of "$N")" ;;
esac
