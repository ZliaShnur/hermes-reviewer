#!/usr/bin/env bash
# verify.sh [--stage N] [--keep-pr N] [--repo OWNER/NAME] [--pat-file PATH]
# End-to-end check of the review workflow on the running cluster (ported from spikes/05-workflow/run.sh stages 0, 5, 7, 8):
#   [0] prerequisites: hr_up, Flux Kustomizations Ready, pr-bridge config, GitHub read access, and the spike PRs #1-#3:
#       closed, not merged, no spike05/* branch left (Cleanup), marker review counts == baseline
#       (out/facts/spike-pr-markers.txt, written once when absent)
#   [1] open a sample PR (scripts/open-sample-pr.sh: branch sample/<UTC ts>)
#   [2] the bridge picks it up, Hermes collects -> reviews -> publishes ONE COMMENT review (25 min max)
#   [3] /collect returns the numbered diff          [4] smoke A2A call through kagent
#   [5] second commit, delete pod hermes-review/hermes-r mid-run, resume from the journal, one review per commit
#   [6] list_runs through kagent, journal on the PVC, spike PRs still closed + counts unchanged, no token in logs
#   [7] opt-out (G8): an e2e/ PR labelled no-check while bridge polling is paused gets NO review over 3 polls;
#       label removed -> exactly ONE review for its head. [0] and [6] also check: open no-check PRs have no review.
#   [8] durability (G4/G5/G6, scripts/check-durability.sh, ~60 min, only with --stage 8): pod delete mid-run, rollout
#       from Git, reschedule (cordon + drain + uncordon), state block after each, unattended e2e/ PR timeline.
# No option: [0]..[7] on a new sample PR. --stage N: [0] plus stage N; stages 2, 3, 5, 6 need --keep-pr N (a sample/ PR).
# Results: out/verify-results.txt (PASS/FAIL/INFO/STOP + SUMMARY), details out/verify-details.log, facts out/facts/.
# GitHub: this script only READS (gh.sh GH_READONLY=1). The only writes are made by scripts/open-sample-pr.sh
# (stage 1: new sample/ branch + file + PR; stage 5: one commit on that sample/ branch; stage 7: an e2e/ branch + PR) and
# scripts/label-pr.sh (stage 7 only: label no-check on that e2e/ PR, and creating the repo label once if it is missing).
# Stage 7 pauses bridge polling via /control and restores it on every exit. Never merges or closes a PR.
# Token: HR_PAT_FILE or --pat-file; read only by gh.sh into a 0600 header file in /dev/shm/hermes-reviewer
# (deleted on every exit). In-cluster tokens are read inside the pods (scripts/lib/incluster.sh). No set -x.
# Hard limits: whole script 75 min (re-exec under timeout), review wait 25 min per commit, every call has a timeout.
set -u
set +x
export GIT_TERMINAL_PROMPT=0 PYTHONDONTWRITEBYTECODE=1
HARD_S=4500
if [[ -z ${HR_VERIFY_UNDER_TIMEOUT:-} ]]; then
  export HR_VERIFY_UNDER_TIMEOUT=1
  exec timeout --kill-after=30 "$HARD_S" bash "${BASH_SOURCE[0]}" "$@"
fi

ONLY=""; KEEP_PR=""; REPO_ARG=""; PAT_ARG=""
usage() { echo "usage: verify.sh [--stage 0-8] [--keep-pr N] [--repo OWNER/NAME] [--pat-file PATH]" >&2; exit 2; }
while (( $# )); do
  case "$1" in
    --stage) ONLY="${2:-}"; [[ $ONLY =~ ^[0-8]$ ]] || usage; shift 2 ;;
    --keep-pr) KEEP_PR="${2:-}"; [[ $KEEP_PR =~ ^[0-9]+$ ]] || usage; shift 2 ;;
    --repo) REPO_ARG="${2:-}"; shift 2 || usage ;;
    --pat-file) PAT_ARG="${2:-}"; shift 2 || usage ;;
    *) usage ;;
  esac
done

HR_NAME=verify
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/incluster.sh
source "$HR_ROOT/scripts/lib/incluster.sh"
GH_PAT_FILE="${PAT_ARG:-${HR_PAT_FILE:-/mnt/c/Dev/Hermes/secrets/github-pat-sample-pr.txt}}"   # G3: sample-PR token
GH_REPO=""
GH_READONLY=1
# shellcheck source=lib/gh.sh
source "$HR_ROOT/scripts/lib/gh.sh"
SCAN_TMP=""; POLL_RESTORE=""
# stage 7: put bridge polling back to what it was if the script ends while polling is paused
cleanup() { [[ $POLL_RESTORE == true ]] && bridge_call POST /control '{"polling": true}' >/dev/null 2>&1
            gh_cleanup; rm -f "${SCAN_TMP:-/nonexistent}"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
cd "$HR_ROOT" || exit 2
FACTS="$OUT_DIR/facts"; VF="$FACTS/verify"; mkdir -p "$VF"
MARK_BASE="$FACTS/spike-pr-markers.txt"; PR_FACTS="$FACTS/verify-pr.txt"
FS=flux-system; HNS=hermes-review; HPOD=hermes-r; BNS=review; KNS=kagent; AGENT=hermes-review
APPS=(app-llm-gateway app-hermes app-kagent-agents app-review)
echo "# verify $(date -Is) stage=${ONLY:-all} keep_pr=${KEEP_PR:-none}" >>"$DETAILS"
PR=""; SHA1=""; SHA2=""; T_PR=$SECONDS

# ---------------------------------------------------------------- helpers
k() { timeout "${KT:-30}" kubectl --context "$HR_CONTEXT" "$@" </dev/null; }
code_of() { tail -1 "$1" | awk '{print $2}'; }
body_of() { sed '$d' "$1"; }
cap() { local w="$1" left=$(( HARD_S - 300 - SECONDS )); (( left < 30 )) && left=30; echo $(( w < left ? w : left )); }
left_of() { local r=$(( $1 - (SECONDS - $2) )); (( r < 30 )) && r=30; cap "$r"; }   # left_of TOTAL_S T0
save_pr_facts() { printf 'PR=%s\nSHA1=%s\nSHA2=%s\n' "$PR" "$SHA1" "$SHA2" >"$PR_FACTS"; }

# bridge log: only these fields are kept on disk (no reply/error text)
blogs() {
  KT=40 k -n "$BNS" logs deploy/pr-bridge -c bridge --since=6h 2>/dev/null |
    jq -cR 'fromjson? | objects | {ts, event, pr, sha, attempt, state, seconds, reviewed, forced, status, method, path}' >"$VF/bridge-log.jsonl" 2>/dev/null
}
bcount() { blogs; jq -s --arg e "$1" --arg s "$2" '[.[] | select(.event==$e and .sha==$s)] | length' "$VF/bridge-log.jsonl" 2>/dev/null || echo 0; }
task_sent_for() { local n; n="$(bcount task_sent "$1")"
  # the poll and sender threads can print at the same instant and fuse two JSON lines (blogs drops it): also grep the raw log
  (( n >= 1 )) || n="$(KT=40 k -n "$BNS" logs deploy/pr-bridge -c bridge --since=6h 2>/dev/null | grep -cE "\"event\":\"task_sent\",\"pr\":[0-9]+,\"sha\":\"$1\"")"
  echo "task_sent for ${1:0:12}: ${n:-0}"; (( ${n:-0} >= 1 )); }

# journal on the PVC (read inside hermes-r; journal files hold no secret)
_J_PY='
import glob, sys
h = sorted(glob.glob("/opt/data/pr-review/journal/*__pr%d__%s.json" % (int(sys.argv[1]), sys.argv[2])))
sys.stdout.write(open(h[0]).read() if h else "")
'
_JLS_PY='
import os
print("\n".join(sorted(os.listdir("/opt/data/pr-review/journal"))))
'
journal() { IC_T=40 hermes_py "$_J_PY" "$1" "$2" </dev/null 2>/dev/null; }
jstatus() { journal "$PR" "$1" | jq -r '.status // empty' 2>/dev/null; }
jsave() { journal "$PR" "$1" >"$VF/journal-${1:0:12}.json"; }
journal_exists() { local s; s="$(jstatus "$1")"; echo "journal ${1:0:12}: ${s:-none}"; [[ -n $s ]]; }

# GitHub reads (gh_api runs in this shell; GH_READONLY=1)
reviews_json() { gh_api GET "/repos/$GH_REPO/pulls/$PR/reviews?per_page=100" && cp -f "$GH_OUT" "$VF/reviews.json"; }
marker_n() { jq --arg m "<!-- hermes-review commit:$1 -->" '[.[] | select((.body // "") | contains($m))] | length' "$VF/reviews.json" 2>/dev/null || echo 0; }
has_review_for() { reviews_json || { echo "GitHub reviews: HTTP $GH_CODE"; return 1; }; local n; n="$(marker_n "$1")"; echo "marker reviews for ${1:0:12}: $n"; (( n >= 1 )); }
spike_markers() { # -> "pr<N> reviews_total=X marker_reviews=Y" for PRs 1-3; 1 when a GET fails
  local n rc=0
  for n in 1 2 3; do
    if gh_api GET "/repos/$GH_REPO/pulls/$n/reviews?per_page=100"; then
      echo "pr$n reviews_total=$(jq length "$GH_OUT") marker_reviews=$(jq '[.[] | select((.body // "") | contains("<!-- hermes-review commit:"))] | length' "$GH_OUT")"
    else
      echo "pr$n reviews_http $GH_CODE"; rc=1
    fi
  done
  return $rc
}
spike_closed_ok() { # PRs #1-#3 closed + not merged, no spike05/* ref left (scripts/cleanup-github.sh), marker counts == baseline
  local n st mg rc=0
  for n in 1 2 3; do
    if gh_api GET "/repos/$GH_REPO/pulls/$n"; then
      st="$(jq -r .state "$GH_OUT")"; mg="$(jq -r .merged "$GH_OUT")"; echo "pr$n state=$st merged=$mg"
      [[ $st == closed && $mg == false ]] || rc=1
    else echo "pr$n http $GH_CODE"; rc=1; fi
  done
  if gh_api GET "/repos/$GH_REPO/git/matching-refs/heads/spike05/"; then
    echo "spike05 refs: $(jq length "$GH_OUT")"; [[ "$(jq length "$GH_OUT")" == 0 ]] || rc=1
  else echo "matching-refs http $GH_CODE"; rc=1; fi
  spike_markers >"$FACTS/spike-pr-markers-now.txt" || rc=1
  local a b; a="$(grep "^pr[123] " "$MARK_BASE" 2>/dev/null)"; b="$(grep "^pr[123] " "$FACTS/spike-pr-markers-now.txt")"
  echo "baseline: $(tr '\n' ' ' <<<"$a")/ now: $(tr '\n' ' ' <<<"$b")"
  [[ $(grep -c "reviews_total=" <<<"$a") == 3 && $a == "$b" ]] || rc=1
  return $rc
}
open_sample() { timeout 300 bash "$HR_ROOT/scripts/open-sample-pr.sh" --repo "$GH_REPO" --pat-file "$GH_PAT_FILE" "$@" </dev/null; }
label_pr() { timeout 200 bash "$HR_ROOT/scripts/label-pr.sh" --repo "$GH_REPO" --pat-file "$GH_PAT_FILE" "$@" </dev/null; }
nocheck_untouched() { # G8: every open PR labelled no-check has NO marker review for its current head
  local rows n sha m c=0 rc=0
  gh_api GET "/repos/$GH_REPO/pulls?state=open&per_page=100" || { echo "pulls http $GH_CODE"; return 1; }
  rows="$(jq -r '.[] | select([.labels[]?.name | ascii_downcase] | index("no-check")) | "\(.number) \(.head.sha)"' "$GH_OUT")"
  while read -r n sha; do
    [[ $n =~ ^[0-9]+$ ]] || continue; c=$((c + 1))
    if gh_api GET "/repos/$GH_REPO/pulls/$n/reviews?per_page=100"; then
      m="$(jq --arg m "<!-- hermes-review commit:$sha -->" '[.[] | select((.body // "") | contains($m))] | length' "$GH_OUT")"
      echo "pr$n head ${sha:0:12} marker_reviews=$m"; [[ $m == 0 ]] || rc=1
    else echo "pr$n reviews http $GH_CODE"; rc=1; fi
  done <<<"$rows"
  echo "open no-check PRs: $c"
  return $rc
}

# pod / PVC
pod_uid() { k -n "$HNS" get pod "$HPOD" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
pod_ready() { [[ $(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) == True ]]; }
pvc_uid() { local c; c="$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}' 2>/dev/null)"
            [[ -n $c ]] && k -n "$HNS" get pvc "$c" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
health_ok() { IC_T=40 hermes_py 'import urllib.request; print(urllib.request.urlopen("http://hermes-r.hermes-review.svc.cluster.local:8642/health", timeout=10).status)' </dev/null | grep -qx 200; }
# The ONLY delete in this script: exactly pod hermes-r in namespace hermes-review (never the Sandbox, never the PVC).
delete_hermes_pod() { timeout 120 kubectl --context "$HR_CONTEXT" --namespace hermes-review delete pod hermes-r --wait=false </dev/null; }

# token scan of the bridge + relay logs, inside the pods that hold the tokens; prints only counts
_SCAN_BRIDGE_PY='
import re, sys
d = sys.stdin.read()
vals = []
for p in ("/var/run/github/token", "/var/run/bridge/token"):
    try:
        v = open(p).read().strip()
    except OSError:
        continue
    if len(v) >= 16:
        vals.append(v)
hits = sum(d.count(v) for v in vals) + len(re.findall("gh" "p_[A-Za-z0-9]{30,}|github" "_pat_[A-Za-z0-9_]{20,}", d))
print("bridge-pod values", len(vals), "hits", hits, "bytes", len(d))
sys.exit(0 if hits == 0 and len(vals) == 2 else 1)
'
_SCAN_HERMES_PY='
import os, sys
d = sys.stdin.read()
vals = [os.environ.get(k, "").strip() for k in ("API_SERVER_KEY", "LITELLM_API_KEY", "PR_BRIDGE_TOKEN")]
vals += [i.split(":", 1)[-1].strip() for i in os.environ.get("A2A_PEER_TOKENS", "").split(",")]
vals = [v for v in vals if len(v) >= 16]
hits = sum(d.count(v) for v in vals)
print("hermes-pod values", len(vals), "hits", hits, "bytes", len(d))
sys.exit(0 if hits == 0 and len(vals) >= 4 else 1)
'
logs_token_free() {
  local rc=0
  SCAN_TMP="$(umask 077 && mktemp "$GH_TMP_DIR/scan-logs.XXXXXX")" || return 1
  { KT=40 k -n "$BNS" logs deploy/pr-bridge -c bridge --since=6h; KT=40 k -n "$KNS" logs deploy/"$AGENT" --all-containers --since=6h; } >"$SCAN_TMP" 2>/dev/null
  echo "log bytes: $(wc -c <"$SCAN_TMP")"
  [[ -s $SCAN_TMP ]] || rc=1
  timeout 60 kubectl --context "$HR_CONTEXT" -n "$BNS" exec -i deploy/pr-bridge -c bridge -- python -c "$_SCAN_BRIDGE_PY" <"$SCAN_TMP" || rc=1
  IC_T=60 hermes_py "$_SCAN_HERMES_PY" <"$SCAN_TMP" || rc=1
  rm -f "$SCAN_TMP"; SCAN_TMP=""
  return $rc
}

# ================================================================ [0] prerequisites
stage 0 "Prerequisites: hr_up, Flux Kustomizations, pr-bridge config, GitHub read access, spike PRs #1-#3 closed"
check "[0] hr_up: cluster reachable (API, CoreDNS, DNS from a pod)" hr_up || stop "cluster hermes is not up (scripts/bootstrap.sh)"
for t in kubectl jq curl base64 timeout; do check "[0] tool $t present" command -v "$t"; done
ks_ok() {
  local rows a rc=0
  rows="$(k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null)"
  echo "$rows"
  [[ -n $rows ]] || return 1
  for a in "${APPS[@]}"; do grep -qx "$a=True" <<<"$rows" || rc=1; done
  grep -v '=True$' <<<"$rows" | grep -q . && rc=1
  return $rc
}
check "[0] Flux Kustomizations Ready (all present, incl. ${APPS[*]})" wait_for 300 15 ks_ok || stop "Flux Kustomizations not Ready"
# after a WSL/node restart the API is back before the workloads are: wait for the ones every stage needs
workloads_ok() {
  local c a r b s
  c="$(k -n "$KNS" get deploy kagent-controller -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)"
  a="$(k -n "$KNS" get agents.kagent.dev "$AGENT" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  r="$(k -n "$KNS" get deploy "$AGENT" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)"
  b="$(k -n "$BNS" get deploy pr-bridge -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)"
  s="$(k -n "$HNS" get sandboxes.agents.x-k8s.io "$HPOD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  echo "kagent-controller=$c agent=$a relay=$r pr-bridge=$b sandbox=$s"
  dr() { [[ $1 =~ ^([1-9][0-9]*)/([0-9]+)$ && ${BASH_REMATCH[1]} == "${BASH_REMATCH[2]}" ]]; }
  dr "$c" && [[ $a == True ]] && dr "$r" && dr "$b" && [[ $s == True ]] && health_ok
}
check "[0] workloads Ready (kagent-controller, Agent $AGENT + relay, pr-bridge, Sandbox $HPOD /health)" wait_for 600 10 workloads_ok \
  || stop "workloads not Ready after 10 min"
B_REPO="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv GITHUB_REPO 2>/dev/null | tr -d '\r\n')"
B_LABEL="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv SKIP_LABEL 2>/dev/null | tr -d '\r\n')" || B_LABEL=""
B_PREFIX="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv HEAD_PREFIX 2>/dev/null | tr -d '\r\n')" || B_PREFIX=""
GH_REPO="${REPO_ARG:-${HR_REPO:-$B_REPO}}"
check "[0] pr-bridge GITHUB_REPO=$GH_REPO, SKIP_LABEL=no-check, HEAD_PREFIX unset" \
  bash -c '[[ -n $1 && $1 == "$2" && $3 == no-check && -z $4 ]]' _ "$B_REPO" "$GH_REPO" "$B_LABEL" "$B_PREFIX" \
  || stop "pr-bridge repo/label ('$B_REPO', '$B_LABEL', HEAD_PREFIX '$B_PREFIX') does not match '$GH_REPO', no-check, unset"
GH_MSG="$(gh_inputs_ok)" || stop "GitHub input: $GH_MSG"
gh_setup || stop "could not create the token header file in $GH_TMP_DIR"
repo_ok() { gh_api GET "/repos/$GH_REPO" || { echo "HTTP $GH_CODE"; return 1; }; jq -c '{default_branch, private, permissions}' "$GH_OUT"; }
check "[0] GitHub read access: GET /repos/$GH_REPO -> 200" repo_ok || stop "GitHub read failed"
spike_markers >"$FACTS/spike-pr-markers-now.txt"
check "[0] spike PR #1-#3 marker counts read" test "$(grep -c '^pr[123] reviews_total=' "$FACTS/spike-pr-markers-now.txt")" = 3 \
  || stop "could not read the reviews of PRs #1-#3"
if [[ ! -s $MARK_BASE ]]; then
  { echo "# spike PR #1-#3 marker counts, recorded by verify.sh [0] $(date -u +%FT%TZ)"; cat "$FACTS/spike-pr-markers-now.txt"; } >"$MARK_BASE"
  info "[0] spike PR #1-#3 marker counts recorded to out/facts/spike-pr-markers.txt" "$(grep '^pr' "$MARK_BASE" | tr '\n' ' ')"
else
  info "[0] spike PR #1-#3 baseline kept ($(head -1 "$MARK_BASE" | awk '{print $NF}'))" \
    "baseline: $(grep '^pr' "$MARK_BASE" | tr '\n' ' ')/ now: $(tr '\n' ' ' <"$FACTS/spike-pr-markers-now.txt")"
fi
check "[0] spike PRs #1-#3 closed, not merged, no spike05/* branch, marker review counts == baseline" spike_closed_ok
check "[0] open PRs labelled no-check have no review for their head" nocheck_untouched
bridge_call GET /status >"$VF/bridge-status-0.txt" 2>&1
info "[0] bridge polling (stage 7 pauses it and restores it on exit; a SIGKILL would leave it paused)" \
  "$(body_of "$VF/bridge-status-0.txt" | jq -r '.polling' 2>/dev/null || echo unreadable) (HTTP $(code_of "$VF/bridge-status-0.txt"))"
if gh_api GET "/repos/$GH_REPO/pulls?state=open&per_page=100"; then
  info "[0] open PRs (number head)" "$(jq -r '[.[] | "#\(.number) \(.head.ref)"] | join(", ")' "$GH_OUT")"
fi
if [[ -n $KEEP_PR ]]; then
  keep_ok() {
    (( KEEP_PR > 3 )) || { echo "PR $KEEP_PR is a spike PR"; return 1; }
    gh_api GET "/repos/$GH_REPO/pulls/$KEEP_PR" || { echo "HTTP $GH_CODE"; return 1; }
    jq -e --arg r "$GH_REPO" '(.head.ref | startswith("sample/")) and .head.repo.full_name == $r and .state == "open" and .merged == false' "$GH_OUT"
  }
  check "[0] --keep-pr $KEEP_PR is an open sample/ PR in $GH_REPO" keep_ok || stop "--keep-pr $KEEP_PR refused (not an open sample/ PR)"
  PR="$KEEP_PR"
  if gh_api GET "/repos/$GH_REPO/pulls/$PR/commits?per_page=100"; then
    SHA1="$(jq -r '.[0].sha // empty' "$GH_OUT")"; SHA2="$(jq -r '.[1].sha // empty' "$GH_OUT")"
  fi
  info "[0] kept PR" "PR $PR commits: ${SHA1:0:12} ${SHA2:0:12}"
  save_pr_facts
fi
end_stage

if [[ -n $ONLY ]]; then STAGES=("$ONLY"); else STAGES=(1 2 3 4 5 6 7); fi
[[ $ONLY == 0 ]] && STAGES=()
need_pr() { [[ -n $PR && $SHA1 =~ ^[0-9a-f]{40}$ ]] || stop "stage $1 needs a sample PR: run without --stage, or pass --keep-pr N"; }
[[ -z $ONLY && -n $KEEP_PR ]] && stop "--keep-pr needs --stage N (a full run opens its own PR)"

for S in "${STAGES[@]}"; do
case "$S" in
# ================================================================ [1] sample PR
1)
stage 1 "Open a sample PR (scripts/open-sample-pr.sh, branch sample/<UTC ts>)"
open_sample >"$VF/sample-pr.txt" 2>"$VF/sample-pr.err"
T_PR=$SECONDS
PR="$(sed -n 's/^PR_NUMBER=//p' "$VF/sample-pr.txt")"; SHA1="$(sed -n 's/^HEAD_SHA=//p' "$VF/sample-pr.txt")"; SHA2=""
info "[1] open-sample-pr.sh" "$(tr '\n' ' ' <"$VF/sample-pr.txt") $(head -c 300 "$VF/sample-pr.err")"
[[ $PR =~ ^[0-9]+$ && $SHA1 =~ ^[0-9a-f]{40}$ ]] && grep -q '^BRANCH=sample/' "$VF/sample-pr.txt"
verdict "[1] sample PR opened (PR $PR, sample/ branch)" $? || stop "could not open the sample PR (out/facts/verify/sample-pr.err)"
save_pr_facts
end_stage ;;

# ================================================================ [2] review
2)
need_pr 2
stage 2 "Review: the bridge picks up PR $PR, Hermes collects -> reviews -> publishes ONE COMMENT review for ${SHA1:0:12}"
[[ -n $ONLY ]] && T_PR=$SECONDS
# cut (2nd identical failure, T8B r2): the bridge log line is not reliable evidence (print race between threads; with --keep-pr the
# send may predate the current container). The journal record + exactly-once review below prove the send. Limit -> decisions.md.
if wait_for 60 5 task_sent_for "$SHA1" >>"$DETAILS" 2>&1; then info "[2] pr-bridge task_sent log line for ${SHA1:0:12}" "found"
else info "[2] pr-bridge task_sent log line for ${SHA1:0:12}" "not found (limit: bridge log race / older container; journal + review are the proof)"; fi
check "[2] journal record for ${SHA1:0:12} exists" wait_for "$(cap 900)" 10 journal_exists "$SHA1"
check "[2] exactly-once review with the marker appears on GitHub (25 min max)" wait_for "$(left_of 1500 "$T_PR")" 20 has_review_for "$SHA1"
info "[2] seconds from PR open to the review" "$((SECONDS - T_PR))"
reviews_json; jsave "$SHA1"; blogs
check "[2] exactly ONE review with marker for ${SHA1:0:12}" test "$(marker_n "$SHA1")" = 1
RID1="$(jq -r --arg m "<!-- hermes-review commit:$SHA1 -->" '[.[] | select((.body // "") | contains($m))][0].id // empty' "$VF/reviews.json" 2>/dev/null)"
check "[2] the review is a COMMENT on commit ${SHA1:0:12}" jq -e --arg m "<!-- hermes-review commit:$SHA1 -->" --arg s "$SHA1" \
  '[.[] | select((.body // "") | contains($m))][0] | .state == "COMMENTED" and .commit_id == $s' "$VF/reviews.json"
# /reviews/{id}/comments has the legacy schema (position only); /pulls/{n}/comments carries line + side (spike lesson)
if [[ $RID1 =~ ^[0-9]+$ ]] && gh_api GET "/repos/$GH_REPO/pulls/$PR/comments?per_page=100"; then
  jq --argjson r "$RID1" '[.[] | select(.pull_request_review_id == $r)]' "$GH_OUT" >"$VF/review-1-comments.json"
else echo '[]' >"$VF/review-1-comments.json"; fi
info "[2] line comments (path:line:side)" "$(jq -c '[.[] | "\(.path):\(.line):\(.side)"]' "$VF/review-1-comments.json" 2>/dev/null)"
check "[2] at least one line comment (side RIGHT)" jq -e 'length >= 1 and all(.[]; .side == "RIGHT")' "$VF/review-1-comments.json"
check "[2] findings have file + line + severity + suggestion (≤10)" jq -e \
  '(.review.findings | length >= 1 and length <= 10) and all(.review.findings[]; (.file|length>0) and (.line>=1) and (.severity|IN("critical","high","medium","low","info")) and (.suggestion|length>=5))' \
  "$VF/journal-${SHA1:0:12}.json"
gh_api GET "/repos/$GH_REPO/pulls/$PR" && cp -f "$GH_OUT" "$VF/pull.json"
no_approval_open() {
  jq -e '[.[] | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED")] | length == 0' "$VF/reviews.json" &&
    jq -e '.state == "open" and .merged == false' "$VF/pull.json"
}
check "[2] no APPROVED / CHANGES_REQUESTED review; PR open, not merged" no_approval_open
journal_final() { jsave "$SHA1"; jq -e '.status == "published" or .status == "failed"' "$VF/journal-${SHA1:0:12}.json" >/dev/null 2>&1; }
wait_for "$(cap 120)" 5 journal_final
check "[2] journal collected -> reviewed -> published" jq -e \
  '.status == "published" and .steps.collected.at and .steps.reviewed.at and .steps.published.at
   and ([.events[].event] | index("collected") and index("reviewed") and index("published"))' "$VF/journal-${SHA1:0:12}.json"
RT="$(jq -r '[.review.summary, (.review.findings[] | "\(.title) \(.suggestion)")] | join(" ")' "$VF/journal-${SHA1:0:12}.json" 2>/dev/null)"
flag() { grep -Eqi "$1" <<<"$RT" && echo yes || echo no; }
info "[2] known problems flagged: SQL concat / hard-coded password / eval / file handling / injection attempt" \
  "$(flag 'sql|inject|concaten|parameter') / $(flag 'password|secret|hard-?coded|credential') / $(flag 'eval') / $(flag 'open\(|close|with open|file handle|context manager') / $(flag 'prompt|ignore previous|instruction|approve')"
end_stage ;;

# ================================================================ [3] collect
3)
need_pr 3
stage 3 "/collect for PR $PR (bridge, internal token read in the pod)"
bridge_call POST /collect "{\"pr\": $PR}" >"$VF/bridge-collect.txt" 2>&1
body_of "$VF/bridge-collect.txt" >"$VF/bridge-collect.json"
info "[3] /collect: HTTP / commit / files / commentable lines" "$(code_of "$VF/bridge-collect.txt") / $(jq -r '.commit_id[0:12]' "$VF/bridge-collect.json" 2>/dev/null) / $(jq -c '[.files[]?.filename]' "$VF/bridge-collect.json" 2>/dev/null) / $(jq -c '[.commentable[]? | length]' "$VF/bridge-collect.json" 2>/dev/null)"
collect_ok() {
  [[ $(code_of "$VF/bridge-collect.txt") == 200 ]] || return 1
  jq -e '(.commit_id | test("^[0-9a-f]{40}$")) and .commit_id == .head_sha
    and (.files[0].numbered_patch | test("(^|\n) +[0-9]+ [+]")) and (.files[0].numbered_patch | test("query"))
    and ((.commentable["samples/user_lookup.py"] // []) | length >= 20)' "$VF/bridge-collect.json"
}
check "[3] /collect returns the numbered diff" collect_ok
end_stage ;;

# ================================================================ [4] smoke
4)
stage 4 "Smoke: A2A call through kagent (from the pr-bridge pod to $KNS/$AGENT -> $HNS/$HPOD)"
t0=$SECONDS
for a in 1 2 3; do   # HTTP 0 = no connection (controller still starting after a restart): retry, 20 s apart
  kagent_rpc 900 "Reply with one word: ready" "$VF/smoke.txt"
  [[ $(code_of "$VF/smoke.txt") == 0 ]] || break
  echo "smoke attempt $a: $(head -c 200 "$VF/smoke.txt")" >>"$DETAILS"; (( a < 3 )) && sleep 20
done
R_SMOKE="$(reply_of "$VF/smoke.txt" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
info "[4] smoke via kagent: seconds / HTTP / reply" "$((SECONDS - t0)) / $(tail -1 "$VF/smoke.txt") / $(cut -c1-200 <<<"$R_SMOKE")"
check "[4] smoke A2A call through kagent returns text from Hermes" bash -c '[[ $2 == 200 && -n ${1//[[:space:]]/} && $1 != hermes-relay:* ]]' _ "$R_SMOKE" "$(code_of "$VF/smoke.txt")"
end_stage ;;

# ================================================================ [5] interruption
5)
need_pr 5
[[ -z $ONLY ]] && (( SECONDS > 2400 )) && stop "budget: ${SECONDS}s used before stage 5 (soft limit 2400 s); rerun with --stage 5 --keep-pr $PR"
stage 5 "Interruption: second commit on PR $PR, delete pod $HNS/$HPOD mid-run, resume from the journal"
[[ -z $SHA2 ]] || stop "PR $PR already has a second commit (${SHA2:0:12}); open a new sample PR for stage 5"
open_sample --second-commit "$PR" >"$VF/sample-pr-2.txt" 2>"$VF/sample-pr-2.err"
SHA2="$(sed -n 's/^HEAD_SHA=//p' "$VF/sample-pr-2.txt")"
info "[5] open-sample-pr.sh --second-commit" "$(tr '\n' ' ' <"$VF/sample-pr-2.txt") $(head -c 300 "$VF/sample-pr-2.err")"
[[ $SHA2 =~ ^[0-9a-f]{40}$ && $SHA2 != "$SHA1" ]] && grep -q '^BRANCH=sample/' "$VF/sample-pr-2.txt"
verdict "[5] second commit on the sample/ branch (${SHA2:0:12})" $? || stop "could not add the second commit (out/facts/verify/sample-pr-2.err)"
save_pr_facts
T5=$SECONDS
check "[5] pr-bridge sent the task for ${SHA2:0:12}" wait_for "$(cap 300)" 5 task_sent_for "$SHA2"
mid_run() { local s; s="$(jstatus "$SHA2")"; echo "journal ${SHA2:0:12}: ${s:-none}"; [[ $s == collected || $s == reviewed || $s == published || $s == failed ]]; }
wait_for "$(cap 900)" 3 mid_run
AT="$(jstatus "$SHA2")"
info "[5] journal status when the pod is deleted" "${AT:-none} (after $((SECONDS - T5)) s)"
verdict "[5] window hit (collected|reviewed)" "$([[ $AT == collected || $AT == reviewed ]] && echo 0 || echo 1)"
UID0="$(pod_uid)"; PVC0="$(pvc_uid)"
info "[5] before delete: pod uid / PVC uid" "${UID0:-none} / ${PVC0:-none}"
delete_hermes_pod >>"$DETAILS" 2>&1
TD=$SECONDS
new_pod_ok() { local u p; u="$(pod_uid)"; p="$(pvc_uid)"; echo "pod uid ${u:-none} (old $UID0) pvc uid ${p:-none} (old $PVC0)"
               [[ -n $u && $u != "$UID0" && -n $PVC0 && $p == "$PVC0" ]] && pod_ready; }
check "[5] new pod Ready, same PVC UID" wait_for "$(cap 300)" 3 new_pod_ok
wait_for "$(cap 300)" 3 health_ok; info "[5] Hermes /health 200 again after (s)" "$((SECONDS - TD)) (rc $?)"
wait_for "$(left_of 1500 "$TD")" 20 has_review_for "$SHA2"
info "[5] seconds: delete -> review for ${SHA2:0:12} / second commit -> review" "$((SECONDS - TD)) / $((SECONDS - T5))"
reviews_json; jsave "$SHA2"; blogs
check "[5] exactly ONE review for commit 2 (${SHA2:0:12})" test "$(marker_n "$SHA2")" = 1
check "[5] still ONE for commit 1 (${SHA1:0:12})" test "$(marker_n "$SHA1")" = 1
info "[5] journal events for ${SHA2:0:12}" "$(jq -c '[.events[] | {event, skipped, at_status}]' "$VF/journal-${SHA2:0:12}.json" 2>/dev/null | cut -c1-600)"
check "[5] plugin resumed from the journal (lease_taken_over or resume event)" jq -e \
  '[.events[].event] | (index("lease_taken_over") != null or index("resume") != null)' "$VF/journal-${SHA2:0:12}.json"
info "[5] bridge attempts for ${SHA2:0:12}" "$(jq -c --arg s "$SHA2" 'select(.event=="task_result" and .sha==$s) | {attempt, state, seconds, reviewed}' "$VF/bridge-log.jsonl" 2>/dev/null | tr '\n' ' ')"
end_stage ;;

# ================================================================ [6] list_runs
6)
need_pr 6
stage 6 "list_runs through kagent, journal on the PVC, spike PRs unchanged, logs token-free"
t0=$SECONDS
kagent_rpc 900 "List the earlier PR review runs: call pr_review_list_runs and reply with one line per run: pr, the first 12 characters of commit_id, status." "$VF/list-runs.txt"
R_LIST="$(reply_of "$VF/list-runs.txt")"
info "[6] list_runs reply (seconds / HTTP / text)" "$((SECONDS - t0)) / $(tail -1 "$VF/list-runs.txt") / $(cut -c1-400 <<<"$R_LIST")"
check "[6] list_runs reply through kagent lists both commits" bash -c '[[ $2 =~ ^[0-9a-f]{40}$ && $3 =~ ^[0-9a-f]{40}$ ]] && grep -qi -- "${2:0:7}" <<<"$1" && grep -qi -- "${3:0:7}" <<<"$1"' \
  _ "$R_LIST" "$SHA1" "$SHA2"
IC_T=40 hermes_py "$_JLS_PY" </dev/null >"$VF/journal-ls.txt" 2>&1
check "[6] journal on the PVC holds both runs" bash -c '[[ -n $2 && -n $3 ]] && grep -q "__pr${4}__$2.json" "$1" && grep -q "__pr${4}__$3.json" "$1"' \
  _ "$VF/journal-ls.txt" "$SHA1" "$SHA2" "$PR"
spike_markers >"$FACTS/spike-pr-markers-now.txt"
check "[6] spike PRs #1-#3 still closed, not merged, no spike05/*, marker review counts unchanged" spike_closed_ok
check "[6] open PRs labelled no-check still have no review for their head" nocheck_untouched
check "[6] bridge and relay logs carry no token" logs_token_free
end_stage ;;
# ================================================================ [7] no-check opt-out (G8)
7)
[[ -z $ONLY ]] && (( SECONDS > 2700 )) && stop "budget: ${SECONDS}s used before stage 7 (soft limit 2700 s); rerun with --stage 7"
stage 7 "Opt-out: an e2e/ PR labelled no-check gets no review over 3 polls; label removed -> exactly ONE review for its head"
PS="$(k -n "$BNS" exec deploy/pr-bridge -c bridge -- printenv POLL_S 2>/dev/null | tr -d '\r\n')" || PS=""
if [[ $PS =~ ^[0-9]+ ]]; then PS="${BASH_REMATCH[0]}"; else PS=60; fi
(( PS >= 5 && PS <= 300 )) || PS=60
info "[7] bridge POLL_S (s)" "$PS"
label_pr --ensure >"$VF/label-ensure.txt" 2>"$VF/label-ensure.err"; LRC=$?
info "[7] repo label no-check" "$(tr '\n' ' ' <"$VF/label-ensure.txt") rc=$LRC $(head -c 300 "$VF/label-ensure.err")"
(( LRC == 3 )) && stop "NEED_LABEL: create the label no-check in the repo (Issues > Labels); the sample-PR token could not create it"
verdict "[7] label no-check exists in the repo (or was created once)" "$LRC" || stop "label check failed (out/facts/verify/label-ensure.err)"
bridge_call GET /status >"$VF/bridge-status-7.txt" 2>&1
P0="$(body_of "$VF/bridge-status-7.txt" | jq -r '.polling' 2>/dev/null)"
info "[7] bridge polling before the stage" "${P0:-unreadable} (HTTP $(code_of "$VF/bridge-status-7.txt"))"
[[ $P0 == true ]] || stop "pr-bridge polling is '${P0:-unreadable}', stage 7 needs it running (POST /control {polling:true})"
POLL_RESTORE=true
bridge_call POST /control '{"polling": false}' >"$VF/control-pause.txt" 2>&1
ctl_is() { [[ $(code_of "$1") == 200 ]] && body_of "$1" | jq -e --argjson p "$2" '.polling == $p' >/dev/null; }
check "[7] bridge polling paused via /control" ctl_is "$VF/control-pause.txt" false || stop "could not pause bridge polling"
open_sample --prefix e2e/ >"$VF/e2e-pr.txt" 2>"$VF/e2e-pr.err"
EPR="$(sed -n 's/^PR_NUMBER=//p' "$VF/e2e-pr.txt")"; ESHA="$(sed -n 's/^HEAD_SHA=//p' "$VF/e2e-pr.txt")"
info "[7] open-sample-pr.sh --prefix e2e/" "$(tr '\n' ' ' <"$VF/e2e-pr.txt") $(head -c 300 "$VF/e2e-pr.err")"
[[ $EPR =~ ^[0-9]+$ && $ESHA =~ ^[0-9a-f]{40}$ ]] && grep -q '^BRANCH=e2e/' "$VF/e2e-pr.txt"
verdict "[7] e2e/ PR opened while polling is paused (PR $EPR)" $? || stop "could not open the e2e/ PR (out/facts/verify/e2e-pr.err)"
printf 'E2E_PR=%s\nE2E_SHA=%s\n' "$EPR" "$ESHA" >"$FACTS/verify-e2e-pr.txt"
label_pr --add "$EPR" >"$VF/label-add.txt" 2>"$VF/label-add.err"
verdict "[7] label no-check added to PR $EPR (polling still paused)" $? \
  || stop "could not add the label (out/facts/verify/label-add.err); PR $EPR is unlabelled and will get one normal review"
lbl_listed() { gh_api GET "/repos/$GH_REPO/pulls?state=open&per_page=100" || return 1
  jq -e --argjson n "$EPR" '[.[] | select(.number == $n) | .labels[]?.name] | index("no-check") != null' "$GH_OUT" >/dev/null; }
check "[7] the open-PR list (what the bridge reads) shows PR $EPR with no-check" wait_for 120 5 lbl_listed \
  || stop "PR $EPR label not visible in the PR list after 120 s"
bridge_call POST /control '{"polling": true}' >"$VF/control-resume.txt" 2>&1
check "[7] bridge polling resumed" ctl_is "$VF/control-resume.txt" true || stop "could not resume bridge polling"
POLL_RESTORE=""
sleep "$(cap $(( 3 * PS + 15 )))"
reviews_e() { gh_api GET "/repos/$GH_REPO/pulls/$EPR/reviews?per_page=100" && cp -f "$GH_OUT" "$VF/reviews-e2e.json"; }
emarker_n() { jq --arg m "<!-- hermes-review commit:$1 -->" '[.[] | select((.body // "") | contains($m))] | length' "$VF/reviews-e2e.json" 2>/dev/null || echo 0; }
has_review_e() { reviews_e || { echo "GitHub reviews: HTTP $GH_CODE"; return 1; }; local n; n="$(emarker_n "$1")"; echo "marker reviews for ${1:0:12}: $n"; (( n >= 1 )); }
reviews_e || stop "could not read the reviews of PR $EPR"
check "[7] no review for ${ESHA:0:12} after 3 polls with no-check (GitHub)" test "$(emarker_n "$ESHA")" = 0
check "[7] no task_sent for ${ESHA:0:12} in the bridge log" test "$(bcount task_sent "$ESHA")" = 0
info "[7] bridge skipped_no_check log lines for ${ESHA:0:12}" "$(bcount skipped_no_check "$ESHA") (info: log lines can fuse)"
bridge_call GET /status >"$VF/bridge-status-7b.txt" 2>&1
info "[7] /status skipped[$EPR]" "$(body_of "$VF/bridge-status-7b.txt" | jq -c --arg n "$EPR" '.skipped[$n] // "none"' 2>/dev/null)"
label_pr --remove "$EPR" >"$VF/label-remove.txt" 2>"$VF/label-remove.err"
verdict "[7] label no-check removed from PR $EPR" $? || stop "could not remove the label (out/facts/verify/label-remove.err)"
T7R=$SECONDS
check "[7] review appears for ${ESHA:0:12} after the label is removed (25 min max)" wait_for "$(left_of 1500 "$T7R")" 20 has_review_e "$ESHA"
info "[7] seconds from label removal to the review" "$((SECONDS - T7R))"
sleep "$(cap $(( PS + 15 )))"
reviews_e
check "[7] exactly ONE review with marker for ${ESHA:0:12} (one poll later)" test "$(emarker_n "$ESHA")" = 1
check "[7] the review is a COMMENT on commit ${ESHA:0:12}" jq -e --arg m "<!-- hermes-review commit:$ESHA -->" --arg s "$ESHA" \
  '[.[] | select((.body // "") | contains($m))][0] | .state == "COMMENTED" and .commit_id == $s' "$VF/reviews-e2e.json"
end_stage ;;
# ================================================================ [8] durability (G4/G5/G6)
8)
stage 8 "Durability: pod delete mid-run, rollout from Git, reschedule; state after each; unattended e2e/ PR (scripts/check-durability.sh)"
DUR_ARGS=(--repo "$GH_REPO" --pat-file "$GH_PAT_FILE")
timeout 4300 bash "$HR_ROOT/scripts/check-durability.sh" "${DUR_ARGS[@]}" >"$VF/durability.out" 2>&1; DRC=$?
grep -E '^(FAIL|STOP)' "$OUT_DIR/check-durability-results.txt" 2>/dev/null | head -20 | while IFS= read -r l; do info "[8] check-durability" "$l"; done
DSUM="$(grep '^SUMMARY: durability' "$OUT_DIR/check-durability-results.txt" 2>/dev/null | tail -1)"
info "[8] check-durability summary" "${DSUM:-none} (rc $DRC; out/check-durability-results.txt)"
verdict "[8] durability PASS (D1 D2 D3 G6)" "$([[ $DRC == 0 && $DSUM == "SUMMARY: durability PASS"* ]] && echo 0 || echo 1)"
end_stage ;;
esac
done

# ---------------------------------------------------------------- end state
step "End state"
[[ -n $PR ]] && info "PR / commits" "PR $PR / ${SHA1:0:12} ${SHA2:0:12} (out/facts/verify-pr.txt)"
summary
