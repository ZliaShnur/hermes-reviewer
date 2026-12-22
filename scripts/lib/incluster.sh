# incluster.sh - calls into the apps from inside their pods (sourced after common.sh; used by tests/check-apps.sh,
# T8 and T9). No token ever passes through the host shell, argv or a log: each helper reads its bearer inside the pod
# (pr-bridge: /var/run/bridge/token; Hermes: $LITELLM_API_KEY from the container env).
#   bridge_call METHOD PATH [JSON]   -> body, last line "HTTP <code>"   (IC_NOAUTH=1: send no Authorization header)
#   kagent_rpc TIMEOUT TEXT OUTFILE [CTX] -> A2A 0.3 message/send to $KAGENT_A2A_URL (from pr-bridge), raw reply in
#                                      OUTFILE; CTX = a fixed contextId ([A-Za-z0-9-], follow-ups in one conversation)
#   hermes_py CODE [ARG...]          -> python3 -c CODE in pod hermes-r, container hermes
#   llm_chat PROMPT                  -> LiteLLM /v1/chat/completions, model reviewer, from inside hermes-r
#   reply_of FILE                    -> agent text of a 0.3 Task/Message (JSON or SSE) in FILE
IC_BRIDGE_NS="${IC_BRIDGE_NS:-review}"
IC_HERMES_NS="${IC_HERMES_NS:-hermes-review}"
IC_HERMES_POD="${IC_HERMES_POD:-hermes-r}"
IC_LITELLM_URL="${IC_LITELLM_URL:-http://litellm.llm-gateway.svc.cluster.local:4000}"

# Runs in the pr-bridge pod: argv METHOD PATH NOAUTH TIMEOUT, JSON body on stdin.
_IC_BRIDGE_PY='
import sys, urllib.request, urllib.error
m, p, noauth, to = sys.argv[1], sys.argv[2], sys.argv[3] == "1", float(sys.argv[4])
b = sys.stdin.buffer.read() or None
h = {"Content-Type": "application/json"} if b else {}
if not noauth:
    h["Authorization"] = "Bearer " + open("/var/run/bridge/token").read().strip()
r = urllib.request.Request("http://127.0.0.1:8080" + p, data=b, method=m, headers=h)
try:
    with urllib.request.urlopen(r, timeout=to) as x: c, body = x.status, x.read()
except urllib.error.HTTPError as e: c, body = e.code, e.read()
except Exception as e: c, body = 0, str(e).encode()
sys.stdout.write(body.decode("utf-8", "replace") + "\nHTTP %d\n" % c)
'
bridge_call() {
  local m="$1" p="$2" b="${3:-}"
  printf '%s' "$b" | timeout 200 kubectl --context "$HR_CONTEXT" -n "$IC_BRIDGE_NS" exec -i deploy/pr-bridge -c bridge -- \
    python -c "$_IC_BRIDGE_PY" "$m" "$p" "${IC_NOAUTH:-0}" 180
}

# Runs in the pr-bridge pod: argv TIMEOUT TEXT; posts what pr-bridge posts (spike 05 rpc_agent) to $KAGENT_A2A_URL.
_IC_RPC_PY='
import sys, os, json, time, urllib.request, urllib.error
to, text = float(sys.argv[1]), sys.argv[2]
n = str(time.time_ns())
ctx = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else "hr-ctx-" + n
req = {"jsonrpc": "2.0", "id": "check-apps", "method": "message/send",
       "params": {"message": {"kind": "message", "messageId": "hr-" + n, "role": "user", "contextId": ctx,
                              "parts": [{"kind": "text", "text": text}]},
                  "configuration": {"blocking": True, "acceptedOutputModes": ["text"]}}}
r = urllib.request.Request(os.environ["KAGENT_A2A_URL"], data=json.dumps(req).encode(), method="POST",
                           headers={"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
try:
    with urllib.request.urlopen(r, timeout=to) as x: c, body = x.status, x.read()
except urllib.error.HTTPError as e: c, body = e.code, e.read()
except Exception as e: c, body = 0, str(e).encode()
sys.stdout.write(body.decode("utf-8", "replace") + "\nHTTP %d\n" % c)
'
kagent_rpc() {
  local to="$1" text="$2" out="$3" ctx="${4:-}"
  [[ -z $ctx || $ctx =~ ^[A-Za-z0-9-]{1,80}$ ]] || { echo "kagent_rpc: bad contextId" >"$out"; return 2; }
  timeout $((to + 30)) kubectl --context "$HR_CONTEXT" -n "$IC_BRIDGE_NS" exec deploy/pr-bridge -c bridge -- \
    python -c "$_IC_RPC_PY" "$to" "$text" "$ctx" >"$out" 2>&1
}

hermes_py() {
  local code="$1"; shift
  timeout "${IC_T:-90}" kubectl --context "$HR_CONTEXT" -n "$IC_HERMES_NS" exec -i "$IC_HERMES_POD" -c hermes -- \
    python3 -c "$code" "$@"
}

# Runs in hermes-r: argv URL PATH PROMPT; the key is read from the container env.
_IC_LLM_PY='
import sys, os, json, urllib.request, urllib.error
u, prompt = sys.argv[1], sys.argv[2]
d = json.dumps({"model": "reviewer", "temperature": 0, "max_tokens": 2000,
                "messages": [{"role": "user", "content": prompt}]}).encode()
r = urllib.request.Request(u + "/v1/chat/completions", data=d, method="POST",
                           headers={"Content-Type": "application/json", "Authorization": "Bearer " + os.environ["LITELLM_API_KEY"]})
try:
    with urllib.request.urlopen(r, timeout=600) as x: c, body = x.status, x.read()
except urllib.error.HTTPError as e: c, body = e.code, e.read()
except Exception as e: c, body = 0, str(e).encode()
sys.stdout.write(body.decode("utf-8", "replace") + "\nHTTP %d\n" % c)
'
llm_chat() { IC_T=640 hermes_py "$_IC_LLM_PY" "$IC_LITELLM_URL" "$1"; }

reply_of() { # spike 05 reply_of: artifacts text, else status message text, else message parts
  sed -e '$d' -e 's/^data: //' "$1" 2>/dev/null | grep '^{' | jq -rs '
    [ .[] | (.result // .) | objects
      | ( [ (.artifacts[]?.parts[]?.text // empty) ] | join(" ") ) as $a
      | ( [ (.status.message.parts[]?.text // empty) ] | join(" ") ) as $s
      | ( if .kind == "message" then [ .parts[]?.text // empty ] | join(" ") else "" end ) as $m
      | (if $a != "" then $a elif $s != "" then $s else $m end) | select(. != "") ] | last // ""' 2>/dev/null | tr -s ' \n' ' '
}
