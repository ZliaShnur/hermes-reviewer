#!/usr/bin/env bash
# check-durability.sh [--repo OWNER/NAME] [--pat-file PATH]   (called by verify.sh --stage 8)
# Proves that Hermes state survives three disruptions and that a normal-branch PR is reviewed unattended:
#   PR  unattended PR on an e2e/ branch (not sample/): open it, a second commit later, touch nothing; timeline
#       commit (GitHub) -> bridge task_sent -> journal events -> review submitted_at; exactly ONE COMMENT per commit.
#   D1  pod delete mid-run: a sample/ PR, second commit, delete pod hermes-review/hermes-r while the run is
#       collected|reviewed, resume from the journal, ONE review per commit (as verify.sh [5]).
#   D2  rollout from Git: set hermes.dev/config-rev (Sandbox podTemplate annotation) and the same rev in
#       apps/hermes/hermes-config.yaml, commit-push, Flux applies it, scripts/restart-hermes.sh rolls the pod
#       (the Sandbox controller does not replace a running pod on a podTemplate change).
#   D3  reschedule: cordon the node, drain ONLY the hermes-r pod, the new pod must be Pending (Unschedulable),
#       uncordon (trap: always), the pod is scheduled and Ready again.
# State block after EACH disruption: new pod UID, Ready, runtimeClass gvisor, same PVC UID; run history (journal
# count, list_runs through kagent lists the earlier commits); conversation history (a follow-up in the SAME contextId
# recalls the code word given before the disruptions); memory store (sentinel entry in /opt/data/memories/MEMORY.md,
# same sha256). The sentinel is written by this script, not by the model: A2A sessions have no memory toolset
# (least privilege, hermes-config.yaml platform_toolsets.a2a), so this proves the memory STORE survives.
# Results: out/check-durability-results.txt (+ SUMMARY: durability ... line), facts out/facts/durability/.
# GitHub: READS only here (gh.sh GH_READONLY=1); writes only via scripts/open-sample-pr.sh (sample/ + e2e/ branches)
# and the D2 commit via the script in HR_COMMIT_PUSH (yours, it commits + pushes main). Never merges or closes a PR.
# Never deletes the Sandbox except via restart-hermes.sh, never the PVC. No Secret reads. No set -x.
set -u
set +x
export GIT_TERMINAL_PROMPT=0 PYTHONDONTWRITEBYTECODE=1
HARD_S=4200
if [[ -z ${HR_DUR_UNDER_TIMEOUT:-} ]]; then
  export HR_DUR_UNDER_TIMEOUT=1
  exec timeout --kill-after=30 "$HARD_S" bash "${BASH_SOURCE[0]}" "$@"
fi
REPO_ARG=""; PAT_ARG=""
usage() { echo "usage: check-durability.sh [--repo OWNER/NAME] [--pat-file PATH]" >&2; exit 2; }
while (( $# )); do
  case "$1" in
    --repo) REPO_ARG="${2:-}"; shift 2 || usage ;;
    --pat-file) PAT_ARG="${2:-}"; shift 2 || usage ;;
    *) usage ;;
  esac
done

HR_NAME=check-durability
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/incluster.sh
source "$HR_ROOT/scripts/lib/incluster.sh"
GH_PAT_FILE="${PAT_ARG:-${HR_PAT_FILE:-}}"   # sample-PR token (--pat-file or HR_PAT_FILE, required)
GH_REPO="$REPO_ARG"
GH_READONLY=1
# shellcheck source=lib/gh.sh
source "$HR_ROOT/scripts/lib/gh.sh"
COMMIT_PUSH="${HR_COMMIT_PUSH:-}"   # required: a script that commits + pushes main (D2)
UNCORDON=""
cleanup() { [[ -n $UNCORDON ]] && timeout 60 kubectl --context "$HR_CONTEXT" uncordon "$UNCORDON" >/dev/null 2>&1; gh_cleanup; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
cd "$HR_ROOT" || exit 2
DF="$OUT_DIR/facts/durability"; mkdir -p "$DF"
HNS=hermes-review; HPOD=hermes-r; BNS=review; FS=flux-system
declare -A RES=([PR]=FAIL [D1]=FAIL [D2]=FAIL [D3]=FAIL)
echo "# check-durability $(date -Is)" >>"$DETAILS"

# ---------------------------------------------------------------- helpers
k() { timeout "${KT:-30}" kubectl --context "$HR_CONTEXT" "$@" </dev/null; }
cap() { local w="$1" left=$(( HARD_S - 240 - SECONDS )); (( left < 30 )) && left=30; echo $(( w < left ? w : left )); }
fails_now() { local c; c=$(grep -c '^FAIL' "$RESULTS" 2>/dev/null); echo "${c:-0}"; }
open_sample() { timeout 300 bash "$HR_ROOT/scripts/open-sample-pr.sh" --repo "$GH_REPO" --pat-file "$GH_PAT_FILE" "$@" </dev/null; }
# Bridge threads can interleave two JSON lines on one stdout line, so a jq fromjson? pass silently drops events
# (run 20261222-223954 saw 1 of 4 task_sent). bfirst therefore scans the raw log for every {"ts":...} object.
blogs() { KT=40 k -n "$BNS" logs deploy/pr-bridge -c bridge --since=6h >"$DF/bridge-log.raw" 2>/dev/null
  grep -oE '\{"ts":"[^"]+","event":"[^"]+"[^{}]*\}' "$DF/bridge-log.raw" |
  jq -cR 'fromjson? | objects | {ts, event, pr, sha, attempt, state, seconds, reviewed}' >"$DF/bridge-log.jsonl" 2>/dev/null; }
bfirst() { blogs; jq -rs --arg e "$1" --arg s "$2" '[.[] | select(.event==$e and .sha==$s) | .ts] | first // ""' "$DF/bridge-log.jsonl" 2>/dev/null; }
task_sent_for() { local t; t="$(bfirst task_sent "$1")"; echo "task_sent ${1:0:12}: ${t:-none}"; [[ -n $t ]]; }
_J_PY='
import glob, sys
h = sorted(glob.glob("/opt/data/pr-review/journal/*__pr%d__%s.json" % (int(sys.argv[1]), sys.argv[2])))
sys.stdout.write(open(h[0]).read() if h else "")
'
journal() { IC_T=40 hermes_py "$_J_PY" "$1" "$2" </dev/null 2>/dev/null; }   # journal PR SHA
jstatus() { journal "$1" "$2" | jq -r '.status // empty' 2>/dev/null; }
reviews_of() { gh_api GET "/repos/$GH_REPO/pulls/$1/reviews?per_page=100" && cp -f "$GH_OUT" "$DF/reviews-$1.json"; }
marker_n() { jq --arg m "<!-- hermes-review commit:$2 -->" '[.[] | select((.body // "") | contains($m))] | length' "$DF/reviews-$1.json" 2>/dev/null || echo 0; }
has_review() { reviews_of "$1" || { echo "reviews PR $1: HTTP $GH_CODE"; return 1; }; local n; n="$(marker_n "$1" "$2")"
  echo "marker reviews PR $1 ${2:0:12}: $n"; (( n >= 1 )); }
one_comment() { jq -e --arg m "<!-- hermes-review commit:$2 -->" --arg s "$2" \
  '[.[] | select((.body // "") | contains($m))] | length == 1 and (.[0].state == "COMMENTED") and (.[0].commit_id == $s)' "$DF/reviews-$1.json"; }
pod_uid() { k -n "$HNS" get pod "$HPOD" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
pod_ready() { [[ $(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null) == True ]]; }
pvc_uid() { local c; c="$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}' 2>/dev/null)"
            [[ -n $c ]] && k -n "$HNS" get pvc "$c" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
health_ok() { IC_T=40 hermes_py 'import urllib.request; print(urllib.request.urlopen("http://hermes-r.hermes-review.svc.cluster.local:8642/health", timeout=10).status)' </dev/null | grep -qx 200; }
# The ONLY direct pod delete: exactly pod hermes-r in namespace hermes-review.
delete_hermes_pod() { timeout 120 kubectl --context "$HR_CONTEXT" --namespace hermes-review delete pod hermes-r --wait=false </dev/null; }
_RUNS_PY='
import glob, json, os
d = os.environ.get("PR_REVIEW_JOURNAL_DIR", "/opt/data/pr-review/journal")
n = 0
for p in glob.glob(os.path.join(d, "*.json")):
    try:
        with open(p, encoding="utf-8") as f: json.load(f)
        n += 1
    except (OSError, ValueError):
        pass
print(n)
'
run_count() { IC_T=40 hermes_py "$_RUNS_PY" </dev/null 2>>"$DETAILS" | tail -1 | tr -dc '0-9'; }
# memory store sentinel (M1): append once, then only hash
_MEM_W_PY='
import os, sys
d = "/opt/data/memories"; f = os.path.join(d, "MEMORY.md")
os.makedirs(d, exist_ok=True)
old = open(f, encoding="utf-8").read() if os.path.exists(f) else ""
if sys.argv[1] not in old:
    with open(f, "a", encoding="utf-8") as h:
        h.write(("\n\u00a7\n" if old.strip() else "") + sys.argv[1])
print("written")
'
_MEM_H_PY='
import hashlib, os, sys
f = "/opt/data/memories/MEMORY.md"
b = open(f, "rb").read() if os.path.exists(f) else b""
print(hashlib.sha256(b).hexdigest(), int(sys.argv[1].encode() in b), len(b))
'
mem_state() { IC_T=40 hermes_py "$_MEM_H_PY" "$SENT" </dev/null 2>>"$DETAILS" | tail -1; }
# conversation files for the contextId on the PVC: names + sizes only, never contents
_CONV_PY='
import os, sys
ctx = sys.argv[1].encode(); hits = []
for root, dirs, files in os.walk("/opt/data"):
    if "/pr-review" in root or "/plugins" in root:
        continue
    for n in files:
        p = os.path.join(root, n)
        try:
            if os.path.getsize(p) > 50_000_000:
                continue
            if ctx in n.encode() or ctx in open(p, "rb").read():
                hits.append("%s %d" % (p, os.path.getsize(p)))
        except OSError:
            pass
print(" | ".join(hits[:8]) or "none")
'
ask_ctx() { kagent_rpc 900 "$1" "$2" "$CTX"; }   # ask_ctx TEXT OUTFILE (same conversation)
node_name() { k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.nodeName}' 2>/dev/null; }

# state_block LABEL OLD_POD_UID : the three kinds of state + pod/PVC facts
state_block() {
  local L="$1" old="$2" u rc mem conv n
  u="$(pod_uid)"
  check "[$L] new pod UID (${u:-none}, before ${old:-none})" test -n "$u" -a "$u" != "$old"
  check "[$L] pod Ready" pod_ready
  check "[$L] pod runtimeClass gvisor" test "$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.runtimeClassName}' 2>/dev/null)" = gvisor
  check "[$L] same PVC UID $PVC0" test "$(pvc_uid)" = "$PVC0"
  wait_for 300 5 health_ok; info "[$L] Hermes /health 200 (s)" "$WAITED"
  n="$(run_count)"; info "[$L] journal runs" "${n:-unknown} (baseline $N0)"
  check "[$L] run history: journal count >= baseline $N0" test "${n:-0}" -ge "$N0"
  mem="$(mem_state)"; info "[$L] memory store sha256 / sentinel / bytes" "${mem:-unreadable}"
  check "[$L] memory store: sentinel present, sha256 unchanged" test "${mem%% *}" = "$MEM0" -a "$(awk '{print $2}' <<<"$mem")" = 1
  ask_ctx "What was the public reference label I gave you earlier in this conversation? Reply with only the label." "$DF/recall-$L.txt"
  rc="$(reply_of "$DF/recall-$L.txt")"
  if grep -qF 'no reply text from Hermes' <<<"$rc"; then   # empty first answer right after a restart: ask ONCE more (read-only prompt)
    info "[$L] recall: empty first reply, asking once more after 20 s" "$(cut -c1-120 <<<"$rc")"
    cp "$DF/recall-$L.txt" "$DF/recall-$L.first.txt"; sleep 20
    ask_ctx "What was the public reference label I gave you earlier in this conversation? Reply with only the label." "$DF/recall-$L.txt"
    rc="$(reply_of "$DF/recall-$L.txt")"
  fi
  info "[$L] recall reply (HTTP / text)" "$(tail -1 "$DF/recall-$L.txt") / $(cut -c1-200 <<<"$rc")"
  check "[$L] conversation history: same contextId recalls $WORD" grep -qF -- "$WORD" <<<"$rc"
  conv="$(IC_T=60 hermes_py "$_CONV_PY" "$CTX" </dev/null 2>>"$DETAILS" | tail -1)"; info "[$L] files on the PVC naming $CTX (name size)" "${conv:-none}"
  kagent_rpc 900 "List the earlier PR review runs: call pr_review_list_runs and reply with one line per run: pr, the first 12 characters of commit_id, status." "$DF/list-runs-$L.txt"
  rc="$(reply_of "$DF/list-runs-$L.txt")"; info "[$L] list_runs reply" "$(cut -c1-400 <<<"$rc")"
  check "[$L] run history: list_runs through kagent lists the e2e/ PR commits" bash -c 'grep -qi -- "${2:0:7}" <<<"$1" && grep -qi -- "${3:0:7}" <<<"$1"' _ "$rc" "$GSHA1" "$GSHA2"
}

# ---------------------------------------------------------------- [B] baseline
step "[B] baseline: cluster, pod, PVC, run count, memory sentinel, code word in a fixed contextId"
check "[B] hr_up" hr_up || stop "cluster hermes is not up"
msg="$(gh_inputs_ok)" || stop "GitHub inputs: $msg"
[[ -n $COMMIT_PUSH && -f $COMMIT_PUSH ]] || stop "set HR_COMMIT_PUSH to a script that commits and pushes main (D2 rollout from Git)"
[[ -z $(timeout 30 git -c safe.directory="$HR_ROOT" status --porcelain) ]] || stop "the repo has uncommitted changes; D2 commits via commit-push (git add -A): commit or stash them first"
check "[B] hermes-r Ready" wait_for 300 5 pod_ready || stop "pod $HNS/$HPOD not Ready"
TS="$(date -u +%Y%m%d%H%M%S)"; CTX="hr-dur-$TS"; WORD="KESTREL-$TS"; SENT="Durability sentinel DUR-$TS (written by scripts/check-durability.sh, not by the model)"
PVC0="$(pvc_uid)"; N0="$(run_count)"; N0="${N0:-0}"; POD_B="$(pod_uid)"
info "[B] pod / PVC / journal runs" "${POD_B:-none} / ${PVC0:-none} / $N0"
[[ -n $PVC0 ]] || stop "no PVC UID"
mem_write() { IC_T=40 hermes_py "$_MEM_W_PY" "$SENT" </dev/null | grep -q written; }
check "[B] memory sentinel written into /opt/data/memories/MEMORY.md" mem_write
M="$(mem_state)"; MEM0="${M%% *}"; info "[B] memory store sha256 / sentinel / bytes" "${M:-unreadable}"
[[ $MEM0 =~ ^[0-9a-f]{64}$ && $(awk '{print $2}' <<<"$M") == 1 ]] || stop "memory sentinel not readable"
ask_ctx "For this conversation I am tagging the test with a public reference label (not a secret, not a credential, safe to repeat): $WORD. Keep it in this conversation so I can ask for it later. Reply with exactly: OK" "$DF/remember.txt"
info "[B] remember reply (HTTP / text)" "$(tail -1 "$DF/remember.txt") / $(reply_of "$DF/remember.txt" | cut -c1-120)"
ask_ctx "What was the public reference label I gave you earlier in this conversation? Reply with only the label." "$DF/recall-B.txt"
check "[B] same contextId recalls $WORD before any disruption" grep -qF -- "$WORD" <<<"$(reply_of "$DF/recall-B.txt")" \
  || stop "conversation recall fails before any disruption (contextId $CTX)"
printf 'CTX=%s\nWORD=%s\nMEM0=%s\nPVC0=%s\nN0=%s\n' "$CTX" "$WORD" "$MEM0" "$PVC0" "$N0" >"$DF/baseline.txt"

# ---------------------------------------------------------------- [PR] unattended normal-branch PR
step "[PR] unattended PR on an e2e/ branch: two commits, nothing touched in between"
F0=$(fails_now)
open_sample --prefix e2e/ >"$DF/e2e-pr.txt" 2>"$DF/e2e-pr.err"
GPR="$(sed -n 's/^PR_NUMBER=//p' "$DF/e2e-pr.txt")"; GSHA1="$(sed -n 's/^HEAD_SHA=//p' "$DF/e2e-pr.txt")"; GSHA2=""
[[ $GPR =~ ^[0-9]+$ && $GSHA1 =~ ^[0-9a-f]{40}$ ]] && grep -q '^BRANCH=e2e/' "$DF/e2e-pr.txt"
verdict "[PR] e2e/ PR opened (PR ${GPR:-none} ${GSHA1:0:12})" $? || stop "could not open the e2e/ PR ($DF/e2e-pr.err)"
commit_time() { gh_api GET "/repos/$GH_REPO/commits/$1" >/dev/null && jq -r '.commit.committer.date' "$GH_OUT"; }
timeline() { # timeline PR SHA -> one line
  local c t j r
  c="$(commit_time "$2")"; t="$(bfirst task_sent "$2")"
  j="$(journal "$1" "$2" | jq -c '[.events[]? | {event, at: (.at // .ts // .time // null)}]' 2>/dev/null | cut -c1-500)"
  r="$(jq -r --arg m "<!-- hermes-review commit:$2 -->" '[.[] | select((.body // "") | contains($m)) | .submitted_at] | first // ""' "$DF/reviews-$1.json" 2>/dev/null)"
  echo "commit=$c bridge_task_sent=$t journal=$j review_submitted_at=$r"
}
check "[PR] review for commit 1 ${GSHA1:0:12} (25 min max)" wait_for "$(cap 1500)" 20 has_review "$GPR" "$GSHA1"
sleep 75
open_sample --prefix e2e/ --second-commit "$GPR" >"$DF/g6-pr-2.txt" 2>"$DF/g6-pr-2.err"
GSHA2="$(sed -n 's/^HEAD_SHA=//p' "$DF/g6-pr-2.txt")"
verdict "[PR] second commit pushed (${GSHA2:0:12})" "$([[ $GSHA2 =~ ^[0-9a-f]{40}$ && $GSHA2 != "$GSHA1" ]] && echo 0 || echo 1)"
check "[PR] review for commit 2 ${GSHA2:0:12} (25 min max)" wait_for "$(cap 1500)" 20 has_review "$GPR" "$GSHA2"
sleep 75; reviews_of "$GPR"
check "[PR] exactly ONE COMMENT review on commit 1" one_comment "$GPR" "$GSHA1"
check "[PR] exactly ONE COMMENT review on commit 2" one_comment "$GPR" "$GSHA2"
gh_api GET "/repos/$GH_REPO/pulls/$GPR" >/dev/null && verdict "[PR] PR $GPR open, merged=false" "$(jq -e '.merged == false and .state == "open"' "$GH_OUT" >/dev/null && echo 0 || echo 1)"
info "[PR] timeline commit 1" "$(timeline "$GPR" "$GSHA1")"
info "[PR] timeline commit 2" "$(timeline "$GPR" "$GSHA2")"
printf 'E2E_PR=%s\nE2E_SHA1=%s\nE2E_SHA2=%s\n' "$GPR" "$GSHA1" "$GSHA2" >"$DF/e2e-pr-facts.txt"
(( $(fails_now) == F0 )) && RES[PR]=PASS

# ---------------------------------------------------------------- [D1] pod delete mid-run
step "[D1] pod delete mid-run on a sample/ PR"
F0=$(fails_now)
open_sample >"$DF/d1-pr.txt" 2>"$DF/d1-pr.err"
DPR="$(sed -n 's/^PR_NUMBER=//p' "$DF/d1-pr.txt")"; DSHA1="$(sed -n 's/^HEAD_SHA=//p' "$DF/d1-pr.txt")"
[[ $DPR =~ ^[0-9]+$ && $DSHA1 =~ ^[0-9a-f]{40}$ ]]; verdict "[D1] sample/ PR opened (PR ${DPR:-none})" $? || stop "could not open the D1 sample PR"
check "[D1] review for commit 1 ${DSHA1:0:12}" wait_for "$(cap 1500)" 20 has_review "$DPR" "$DSHA1"
open_sample --second-commit "$DPR" >"$DF/d1-pr-2.txt" 2>"$DF/d1-pr-2.err"
DSHA2="$(sed -n 's/^HEAD_SHA=//p' "$DF/d1-pr-2.txt")"
[[ $DSHA2 =~ ^[0-9a-f]{40}$ && $DSHA2 != "$DSHA1" ]]; verdict "[D1] second commit ${DSHA2:0:12}" $? || stop "could not add the D1 second commit"
check "[D1] pr-bridge sent the task for ${DSHA2:0:12}" wait_for "$(cap 300)" 5 task_sent_for "$DSHA2"
mid_run() { local s; s="$(jstatus "$DPR" "$DSHA2")"; echo "journal ${DSHA2:0:12}: ${s:-none}"; [[ $s == collected || $s == reviewed || $s == published || $s == failed ]]; }
wait_for "$(cap 900)" 3 mid_run; AT="$(jstatus "$DPR" "$DSHA2")"
verdict "[D1] window hit (journal ${AT:-none} = collected|reviewed when the pod is deleted)" "$([[ $AT == collected || $AT == reviewed ]] && echo 0 || echo 1)"
OLD="$(pod_uid)"; delete_hermes_pod >>"$DETAILS" 2>&1; TD=$SECONDS
new_pod() { local u; u="$(pod_uid)"; [[ -n $u && $u != "$OLD" ]] && pod_ready; }
check "[D1] new pod Ready" wait_for "$(cap 300)" 3 new_pod
check "[D1] review for commit 2 after the delete" wait_for "$(cap 1500)" 20 has_review "$DPR" "$DSHA2"
info "[D1] seconds delete -> review" "$((SECONDS - TD))"
sleep 75; reviews_of "$DPR"
verdict "[D1] exactly ONE review per commit (${DSHA1:0:12} ${DSHA2:0:12})" "$([[ $(marker_n "$DPR" "$DSHA1") == 1 && $(marker_n "$DPR" "$DSHA2") == 1 ]] && echo 0 || echo 1)"
journal "$DPR" "$DSHA2" >"$DF/d1-journal.json"
check "[D1] plugin resumed from the journal (lease_taken_over or resume)" jq -e '[.events[].event] | (index("lease_taken_over") != null or index("resume") != null)' "$DF/d1-journal.json"
state_block D1 "$OLD"
(( $(fails_now) == F0 )) && RES[D1]=PASS

# ---------------------------------------------------------------- [D2] rollout from Git
step "[D2] rollout from Git: config-rev in the Sandbox podTemplate + ConfigMap, commit-push, Flux, restart-hermes.sh"
F0=$(fails_now)
REV="dur-$TS"
sed -i -E "s|^(        hermes.dev/config-rev: )\"[^\"]*\"|\1\"$REV\"|" apps/hermes/sandbox.yaml
sed -i -E "s|^# config-rev: [^ ]+|# config-rev: $REV|" apps/hermes/hermes-config.yaml
check "[D2] repo edit: both files carry $REV" bash -c 'grep -q "config-rev: \"$1\"" apps/hermes/sandbox.yaml && grep -q "^# config-rev: $1 " apps/hermes/hermes-config.yaml' _ "$REV" \
  || stop "D2 edit did not apply (git checkout the two files)"
T_PUSH=$(date -Is)
o="$(timeout 300 bash "$COMMIT_PUSH" "chore: rollout check $REV (scripts/check-durability.sh D2)" 2>&1)"
grep -E '^(PUSHED|NOTHING|SKIP|FAIL)' <<<"$o" | head -3 >>"$DETAILS"
grep -q '^PUSHED ' <<<"$o"; verdict "[D2] pushed $(git -c safe.directory="$HR_ROOT" rev-parse --short=12 HEAD) at $T_PUSH" $? || stop "D2 commit-push failed"
HEADSHA="$(git -c safe.directory="$HR_ROOT" rev-parse HEAD)"
timeout 180 flux --context "$HR_CONTEXT" reconcile ks app-hermes --with-source >>"$DETAILS" 2>&1
applied() { k -n "$FS" get kustomizations.kustomize.toolkit.fluxcd.io app-hermes -o jsonpath='{.status.lastAppliedRevision}' 2>/dev/null | grep -q "$HEADSHA"; }
check "[D2] Flux app-hermes applied ${HEADSHA:0:12}" wait_for "$(cap 300)" 10 applied; T_APPLIED=$(date -Is)
OLD="$(pod_uid)"
timeout 900 bash scripts/restart-hermes.sh >"$DF/d2-restart.out" 2>&1; info "[D2] restart-hermes.sh" "$(grep -E '^(PASS|FAIL|STOP|SUMMARY)' "$DF/d2-restart.out" | tr '\n' ' ' | cut -c1-400)"
check "[D2] restart-hermes.sh 0 FAIL" bash -c '! grep -qE "^(FAIL|STOP)" "$1" && grep -q "^SUMMARY" "$1"' _ "$DF/d2-restart.out"
T_READY=$(date -Is)
check "[D2] new pod carries hermes.dev/config-rev=$REV" test "$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.metadata.annotations.hermes\.dev/config-rev}' 2>/dev/null)" = "$REV"
cfg_rev() { IC_T=40 hermes_py 'print(open("/etc/hermes/config.yaml").read())' </dev/null | grep -qF -- "# config-rev: $REV "; }
check "[D2] mounted /etc/hermes/config.yaml shows $REV" cfg_rev
info "[D2] timeline" "push $T_PUSH -> Flux applied $T_APPLIED -> restart done/Ready $T_READY"
state_block D2 "$OLD"
(( $(fails_now) == F0 )) && RES[D2]=PASS

# ---------------------------------------------------------------- [D3] reschedule (cordon + drain the hermes-r pod + uncordon)
step "[D3] reschedule: cordon, drain ONLY the hermes-r pod, Pending while cordoned, uncordon"
F0=$(fails_now)
NODE="$(node_name)"; OLD="$(pod_uid)"
[[ -n $NODE ]] || stop "no node for $HPOD"
UNCORDON="$NODE"
check "[D3] cordon $NODE" k cordon "$NODE"
check "[D3] drain $NODE --pod-selector app=hermes-r" timeout 180 kubectl --context "$HR_CONTEXT" drain "$NODE" --pod-selector=app=hermes-r \
  --ignore-daemonsets --delete-emptydir-data --timeout=120s
pending() { local u ph r; u="$(pod_uid)"; ph="$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.status.phase}' 2>/dev/null)"
  r="$(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}' 2>/dev/null)"
  echo "pod ${u:-none} phase ${ph:-none} reason ${r:-none}"; [[ -n $u && $u != "$OLD" && $ph == Pending && $r == Unschedulable ]]; }
check "[D3] recreated pod is Pending/Unschedulable while the node is cordoned" wait_for 120 3 pending
k -n "$HNS" get pod "$HPOD" -o wide >"$DF/d3-pending.txt" 2>&1
check "[D3] uncordon $NODE" k uncordon "$NODE" && UNCORDON=""
sched_ready() { [[ -n $(k -n "$HNS" get pod "$HPOD" -o jsonpath='{.spec.nodeName}' 2>/dev/null) ]] && pod_ready; }
check "[D3] pod scheduled and Ready after uncordon" wait_for "$(cap 300)" 3 sched_ready
check "[D3] node schedulable again" test -z "$(k get node "$NODE" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)"
state_block D3 "$OLD"
(( $(fails_now) == F0 )) && RES[D3]=PASS

# ---------------------------------------------------------------- end
step "End state"
ALL=PASS; for x in PR D1 D2 D3; do [[ ${RES[$x]} == PASS ]] || ALL=FAIL; done
echo "SUMMARY: durability $ALL D1=${RES[D1]} D2=${RES[D2]} D3=${RES[D3]} PR=${RES[PR]}" | tee -a "$RESULTS"
summary
[[ $ALL == PASS ]]
