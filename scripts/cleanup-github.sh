#!/usr/bin/env bash
# cleanup-github.sh --repo OWNER/NAME --pat-file PATH [--dry-run]
# Closes the spike PRs #1-#3 by deleting their spike05/* head branches (decision D1: never merge them). GitHub closes
# a PR whose head branch is deleted; the PR and its reviews stay visible. GitHub REST only (bash, curl, jq; git only for
# a public read-only ls-remote).
# Safety (the repo is also the public submission repo):
#   - deletes ONLY refs named spike05/<name> (<name> ^[A-Za-z0-9._-]+$) whose head SHA is one of the 3 known spike SHAs
#     (7d198f2, 56f3e5a, 4063a65) and whose PR is #1, #2 or #3, not merged. Anything else -> refuse, delete NOTHING.
#   - main, sample/* and every other ref are never written. No force, no PATCH, no merge; a DELETE is never retried.
#   - scripts/lib/gh.sh allows the DELETE only with GH_ALLOW_SPIKE05_DELETE=1 (set here only) and only for spike05/<name>.
#   - --dry-run makes no write: it prints "WOULD delete <ref> <sha> (PR #n)" for each ref.
# Output: one line per check + "SUMMARY: cleanup PASS|FAIL deleted=<n> prs_closed=<n> main_unchanged=<yes|no>".
# Token (sample-PR token: Contents RW, Pull requests RW): read only by gh.sh into a 0600 header file in
# /dev/shm/hermes-reviewer, deleted on every exit. Never echoed. No set -x.
set -u
set +x
export GIT_TERMINAL_PROMPT=0
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "cleanup-github: $*" >&2; echo "SUMMARY: cleanup FAIL deleted=0 prs_closed=0 main_unchanged=unknown"; exit 1; }

REPO_ARG=""; PAT_ARG=""; DRY=0
while (( $# )); do
  case "$1" in
    --repo) REPO_ARG="${2:-}"; shift 2 || die "--repo needs OWNER/NAME" ;;
    --pat-file) PAT_ARG="${2:-}"; shift 2 || die "--pat-file needs a path" ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) die "unknown argument '$1' (usage: --repo OWNER/NAME --pat-file PATH [--dry-run])" ;;
  esac
done
GH_REPO="$REPO_ARG"
GH_PAT_FILE="${PAT_ARG:-${HR_PAT_FILE:-}}"
GH_READONLY=0
GH_ALLOW_SPIKE05_DELETE=0          # switched on only right around the DELETE calls below
# shellcheck source=lib/gh.sh
source "$HERE/lib/gh.sh"
trap gh_cleanup EXIT
trap 'exit 130' INT TERM HUP
for t in curl jq timeout git; do command -v "$t" >/dev/null || die "$t missing"; done
msg="$(gh_inputs_ok)" || die "$msg"
OWNER="${GH_REPO%%/*}"
KNOWN_SHAS=(7d198f2 56f3e5a 4063a65)
SPIKE_PRS=(1 2 3)
known_sha() { local s; for s in "${KNOWN_SHAS[@]}"; do [[ $1 == "$s"* ]] && return 0; done; return 1; }
spike_pr() { local n; for n in "${SPIKE_PRS[@]}"; do [[ $1 == "$n" ]] && return 0; done; return 1; }
FAILS=0
ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*"; FAILS=$((FAILS + 1)); }

# ---- before: main sha, the spike05 refs, their PRs and review counts
gh_api GET "/repos/$GH_REPO/git/ref/heads/main" || die "GET main ref: HTTP $GH_CODE"
MAIN_BEFORE="$(jq -r '.object.sha // empty' "$GH_OUT")"
[[ $MAIN_BEFORE =~ ^[0-9a-f]{40}$ ]] || die "main sha unreadable"
echo "INFO main before ${MAIN_BEFORE:0:12}"
gh_api GET "/repos/$GH_REPO/git/matching-refs/heads/spike05/" || die "GET matching-refs spike05/: HTTP $GH_CODE"
mapfile -t ROWS < <(jq -r '.[] | "\(.ref) \(.object.sha)"' "$GH_OUT")
echo "INFO spike05 refs found: ${#ROWS[@]}"
PLAN=()                                   # "branch sha pr reviews"
for row in "${ROWS[@]}"; do
  ref="${row%% *}"; sha="${row##* }"; br="${ref#refs/heads/}"
  [[ $ref == "refs/heads/$br" && $br =~ ^spike05/[A-Za-z0-9._-]+$ && $br != *..* ]] || { bad "refuse $ref: name not spike05/<name>"; continue; }
  known_sha "$sha" || { bad "refuse $br ${sha:0:12}: sha not one of ${KNOWN_SHAS[*]}"; continue; }
  gh_api GET "/repos/$GH_REPO/pulls?state=all&head=$OWNER:$br&per_page=100" || { bad "refuse $br: GET pulls HTTP $GH_CODE"; continue; }
  prs="$(jq -r '[.[] | select(.head.ref == $b) | .number] | map(tostring) | join(" ")' --arg b "$br" "$GH_OUT")"
  merged="$(jq -r '[.[] | select(.head.ref == $b) | select(.merged_at != null)] | length' --arg b "$br" "$GH_OUT")"
  [[ $prs =~ ^[0-9]+$ ]] && spike_pr "$prs" || { bad "refuse $br: PRs on this head = '$prs' (need exactly one of #1-#3)"; continue; }
  [[ $merged == 0 ]] || { bad "refuse $br: PR #$prs is merged"; continue; }
  gh_api GET "/repos/$GH_REPO/pulls/$prs/reviews?per_page=100" || { bad "refuse $br: GET reviews HTTP $GH_CODE"; continue; }
  rv="$(jq length "$GH_OUT")"
  PLAN+=("$br $sha $prs $rv")
  ok "candidate $br ${sha:0:12} PR #$prs reviews=$rv"
done
(( FAILS == 0 )) || die "refused $FAILS ref(s); nothing deleted"

if (( DRY )); then
  for p in "${PLAN[@]}"; do read -r br sha pr rv <<<"$p"; echo "WOULD delete refs/heads/$br ${sha:0:12} (PR #$pr, reviews=$rv)"; done
  echo "SUMMARY: cleanup PASS deleted=0 prs_closed=0 main_unchanged=yes would_delete=${#PLAN[@]} dry_run=1"
  exit 0
fi

# ---- real run: one DELETE per ref, never retried
DELETED=0
for p in "${PLAN[@]}"; do
  read -r br sha pr rv <<<"$p"
  GH_ALLOW_SPIKE05_DELETE=1
  gh_api DELETE "/repos/$GH_REPO/git/refs/heads/$br"; code="$GH_CODE"
  GH_ALLOW_SPIKE05_DELETE=0
  if [[ $code == 204 ]]; then ok "deleted refs/heads/$br ${sha:0:12} (PR #$pr) HTTP $code"; DELETED=$((DELETED + 1))
  else bad "delete refs/heads/$br HTTP $code (not retried)"; fi
done

# ---- after: PRs closed, not merged, reviews still visible; main unchanged; no spike05 on origin
CLOSED=0
for p in "${PLAN[@]}"; do
  read -r br sha pr rv <<<"$p"
  st=""; mg=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    if gh_api GET "/repos/$GH_REPO/pulls/$pr"; then
      st="$(jq -r .state "$GH_OUT")"; mg="$(jq -r .merged "$GH_OUT")"
      [[ $st == closed ]] && break
    fi
    sleep 5
  done
  if [[ $st == closed && $mg == false ]]; then ok "PR #$pr state=closed merged=false"; CLOSED=$((CLOSED + 1))
  else bad "PR #$pr state=$st merged=$mg"; fi
  if gh_api GET "/repos/$GH_REPO/pulls/$pr/reviews?per_page=100" && [[ "$(jq length "$GH_OUT")" == "$rv" ]]; then
    ok "PR #$pr reviews still visible ($rv)"
  else bad "PR #$pr reviews now '$(jq length "$GH_OUT" 2>/dev/null)' (was $rv, HTTP $GH_CODE)"; fi
done
LS="$(timeout 60 git -c credential.helper= ls-remote "https://github.com/$GH_REPO.git" 2>/dev/null)"
MAIN_AFTER="$(awk '$2 == "refs/heads/main" {print $1}' <<<"$LS")"
if [[ -n $MAIN_AFTER && $MAIN_AFTER == "$MAIN_BEFORE" ]]; then MU=yes; ok "main unchanged ${MAIN_AFTER:0:12}"; else MU=no; bad "main before ${MAIN_BEFORE:0:12} after '${MAIN_AFTER:0:12}'"; fi
if [[ -n $LS ]] && ! grep -q 'refs/heads/spike05/' <<<"$LS"; then ok "public ls-remote: no spike05/* heads"; else bad "public ls-remote: spike05/* still present or ls-remote failed"; fi
if (( FAILS == 0 )); then R=PASS; else R=FAIL; fi
echo "SUMMARY: cleanup $R deleted=$DELETED prs_closed=$CLOSED main_unchanged=$MU"
(( FAILS == 0 ))
