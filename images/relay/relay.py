#!/usr/bin/env python3
"""hermes-relay: kagent 0.10.7 BYO agent -> Hermes (A2A 1.0). Stdlib only.

kagent 0.10.7 runs this image as the BYO Agent's Deployment and dials http://hermes-review.kagent:8080/ with
legacy A2A 0.3 JSON-RPC (a2a-go v2.5.0 a2av0 transport): `message/send` / `message/stream`, role "user",
parts {"kind":"text","text":...}, result = a Task (kind "task", lowercase state) or a Message.
Hermes (Sandbox hermes-r) speaks A2A 1.0 JSON-RPC: blocking `SendMessage`, header `A2A-Version: 1.0`,
role ROLE_USER, reply in result.task.status.message.parts[].text, `GetTask` for polling.

  GET  /.well-known/agent-card.json, /.well-known/agent.json  static 0.3 card (kagent's readiness probe)
  GET  /healthz                                               200
  POST /   message/send    -> SendMessage (+ GetTask fallback) -> Task{kind:task, state:completed, ...}
           message/stream  -> same blocking call, then ONE final SSE event (Task, or status-update final:true
                              when RELAY_STREAM_EVENT=status)
           tasks/get       -> GetTask, converted
           anything else   -> JSON-RPC error (always HTTP 200: a2a-go treats non-200 as transport failure)
The contextId is forwarded, so Hermes keeps one conversation per kagent session. The bearer token comes from
env HERMES_TOKEN (Secret) and is never logged; the inbound Authorization header (kagent forwards the caller's)
is ignored. One JSON log line per request on stdout: method, A2A-Version, path, status, latency, roles, ids.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERMES_URL = os.environ.get("HERMES_URL", "http://hermes-r.hermes-review.svc.cluster.local:9900/")
HERMES_TIMEOUT = float(os.environ.get("HERMES_TIMEOUT", "300"))
STREAM_EVENT = os.environ.get("RELAY_STREAM_EVENT", "task")      # task | status
POLL_S = float(os.environ.get("RELAY_POLL_S", "3"))
PORT = int(os.environ.get("PORT", "8080"))
CARD_PATHS = ("/.well-known/agent-card.json", "/.well-known/agent.json")
SAFE_HEADERS = ("a2a-version", "content-type", "accept", "user-agent", "x-user-id", "x-a2a-extensions",
                "a2a-extensions", "x-forwarded-for")
TERMINAL = ("completed", "failed", "canceled", "rejected", "input-required", "auth-required")


class RelayError(Exception):
    pass


def iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def log(**kv):
    print(json.dumps({"ts": iso(), **kv}, separators=(",", ":"), default=str), flush=True)


def new_id():
    return str(uuid.uuid4())


def card():
    return {
        "name": "hermes",
        "description": "Hermes Agent (agent-sandbox Sandbox hermes-r) via hermes-relay",
        "url": os.environ.get("RELAY_PUBLIC_URL", "http://hermes.kagent:8080/"),
        "version": "0.1.0",
        "protocolVersion": "0.3.0",
        "preferredTransport": "JSONRPC",
        "capabilities": {"streaming": True, "pushNotifications": False, "stateTransitionHistory": False},
        "defaultInputModes": ["text"],
        "defaultOutputModes": ["text"],
        "skills": [{"id": "chat", "name": "chat", "description": "One text turn, answered by Hermes",
                    "tags": ["hermes"]}],
    }


def texts_of(parts):
    return [p["text"] for p in (parts or []) if isinstance(p, dict) and isinstance(p.get("text"), str)]


def v03_state(s):
    s = (s or "").strip()
    if s.upper().startswith("TASK_STATE_"):
        s = s[len("TASK_STATE_"):]
    return s.lower().replace("_", "-") or "unknown"


def hermes_rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": "relay-" + uuid.uuid4().hex[:12], "method": method,
                       "params": params}).encode()
    req = urllib.request.Request(HERMES_URL, data=body, method="POST",
                                 headers={"Content-Type": "application/json", "Accept": "application/json",
                                          "A2A-Version": "1.0"})
    token = os.environ.get("HERMES_TOKEN", "").strip()
    if token:
        req.add_header("Authorization", "Bearer " + token)
    path = urllib.parse.urlparse(HERMES_URL).path or "/"
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=HERMES_TIMEOUT) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except Exception as e:  # timeout, refused, DNS
        log(dir="upstream", method=method, a2a_version="1.0", path=path, status="error",
            latency_ms=int((time.monotonic() - t0) * 1000), token=bool(token), error=str(e)[:200])
        raise RelayError(f"upstream {method} failed: {e}")
    log(dir="upstream", method=method, a2a_version="1.0", path=path, status=status,
        latency_ms=int((time.monotonic() - t0) * 1000), token=bool(token), bytes=len(raw))
    try:
        doc = json.loads(raw)
    except ValueError:
        raise RelayError(f"upstream {method}: HTTP {status}, non-JSON body {raw[:200]!r}")
    if doc.get("error") is not None:
        raise RelayError(f"upstream {method}: HTTP {status}, error {json.dumps(doc['error'])[:300]}")
    return doc.get("result") or {}


def hermes_reply(result):
    """-> (text, task_id, v0.3 state, hermes contextId) from a SendMessage or GetTask result."""
    task = result.get("task") if isinstance(result.get("task"), dict) else None
    if task is None and isinstance(result.get("status"), dict):
        task = result                                           # GetTask returns the bare Task
    if task is None:                                            # a direct Message reply
        msg = result.get("message") if isinstance(result.get("message"), dict) else result
        text = " ".join(texts_of(msg.get("parts"))).strip()
        return text, msg.get("taskId") or "", "completed" if text else "unknown", msg.get("contextId") or ""
    status = task.get("status") or {}
    text = " ".join(texts_of((status.get("message") or {}).get("parts"))).strip()
    if not text:
        text = " ".join(t for a in task.get("artifacts") or [] for t in texts_of(a.get("parts"))).strip()
    return text, task.get("id") or "", v03_state(status.get("state")), task.get("contextId") or ""


def v03_task(task_id, ctx, state, text):
    msg = {"kind": "message", "messageId": new_id(), "role": "agent", "contextId": ctx, "taskId": task_id,
           "parts": [{"kind": "text", "text": text}]}
    task = {"kind": "task", "id": task_id, "contextId": ctx,
            "status": {"state": state, "message": msg, "timestamp": iso()}}
    if text and state == "completed":
        task["artifacts"] = [{"artifactId": new_id(), "name": "hermes-reply",
                              "parts": [{"kind": "text", "text": text}]}]
    return task


def do_send(params, note):
    m = params.get("message") or {}
    prompt = "\n".join(texts_of(m.get("parts"))).strip()
    ctx = m.get("contextId") or new_id()
    note.update(in_role=m.get("role"), in_kind=m.get("kind"), part_kinds=[p.get("kind") for p in m.get("parts") or []
                                                                         if isinstance(p, dict)],
                context_id=m.get("contextId"), task_id=m.get("taskId"), message_id=m.get("messageId"),
                # keys + blocking only: a caller-supplied pushNotificationConfig.token must not reach the log
                configuration_keys=sorted((params.get("configuration") or {}).keys()),
                blocking=(params.get("configuration") or {}).get("blocking"), prompt_chars=len(prompt))
    up = {"message": {"messageId": m.get("messageId") or new_id(), "role": "ROLE_USER", "contextId": ctx,
                      "parts": [{"text": prompt}]},
          "configuration": {"blocking": True}}
    t0 = time.monotonic()
    try:
        text, tid, state, hctx = hermes_reply(hermes_rpc("SendMessage", up))
        polls = 0
        while not text and tid and state not in TERMINAL and time.monotonic() - t0 < HERMES_TIMEOUT - 10:
            time.sleep(POLL_S)
            polls += 1
            text, _, state, _ = hermes_reply(hermes_rpc("GetTask", {"id": tid, "historyLength": 20}))
        note.update(hermes_task=tid, hermes_state=state, hermes_context=hctx, gettask_polls=polls)
        if not text:
            text, state = f"hermes-relay: no reply text from Hermes (state={state})", "failed"
        elif state not in TERMINAL:
            state = "completed"
    except RelayError as e:
        tid, text, state = "", f"hermes-relay: {e}", "failed"
    task = v03_task(tid or new_id(), ctx, state, text)
    note.update(out_kind="task", out_state=state, reply_chars=len(text), upstream_ms=int((time.monotonic() - t0) * 1000))
    return task


def do_get(params, note):
    tid = params.get("id") or ""
    note.update(task_id=tid)
    text, _, state, hctx = hermes_reply(hermes_rpc("GetTask", {"id": tid, "historyLength": params.get("historyLength") or 20}))
    note.update(out_kind="task", out_state=state, reply_chars=len(text))
    return v03_task(tid, hctx, state, text)


def rpc_error(rid, code, message):
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}}


class Handler(BaseHTTPRequestHandler):
    server_version = "hermes-relay/1.0"
    protocol_version = "HTTP/1.0"         # close after each response; SSE ends when the socket closes

    def log_message(self, *a):            # our own JSON lines only
        pass

    def _note(self):
        h = {k: v for k, v in self.headers.items() if k.lower() in SAFE_HEADERS}
        return {"dir": "inbound", "http": self.command, "path": self.path, "a2a_version": self.headers.get("A2A-Version"),
                "headers": h, "header_names": sorted(k.lower() for k in self.headers.keys()),
                "auth_present": "authorization" in (k.lower() for k in self.headers.keys())}

    def _send(self, code, obj, ctype="application/json"):
        data = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        t0, note = time.monotonic(), self._note()
        p = urllib.parse.urlparse(self.path).path
        if p in CARD_PATHS:
            code = 200
            self._send(200, card())
        elif p in ("/healthz", "/readyz"):
            code = 200
            self._send(200, b"ok", "text/plain")
        else:
            code = 404
            self._send(404, {"error": "not found"})
        if p not in ("/healthz", "/readyz") and not (p in CARD_PATHS and os.environ.get("RELAY_LOG_PROBES") != "1"):
            log(**note, status=code, latency_ms=int((time.monotonic() - t0) * 1000))

    def do_POST(self):
        t0, note = time.monotonic(), self._note()
        rid, method, stream = None, None, False
        try:
            n = int(self.headers.get("Content-Length") or 0)
            req = json.loads(self.rfile.read(n) or b"null")
        except (ValueError, OSError):
            req = None
        try:
            if not isinstance(req, dict):
                out = rpc_error(None, -32700, "parse error")
            else:
                rid, method, params = req.get("id"), req.get("method"), req.get("params") or {}
                note["method"] = method
                if method == "message/send":
                    out = {"jsonrpc": "2.0", "id": rid, "result": do_send(params, note)}
                elif method == "message/stream":
                    stream = True
                    task = do_send(params, note)
                    if STREAM_EVENT == "status":
                        ev = {"kind": "status-update", "taskId": task["id"], "contextId": task["contextId"],
                              "status": task["status"], "final": True}
                    else:
                        ev = task
                    note["sse_event"] = ev["kind"]
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    self.wfile.write(b"data: " + json.dumps({"jsonrpc": "2.0", "id": rid, "result": ev}).encode() + b"\n\n")
                    self.wfile.flush()
                    out = None
                elif method == "tasks/get":
                    out = {"jsonrpc": "2.0", "id": rid, "result": do_get(params, note)}
                elif method == "tasks/cancel":
                    out = rpc_error(rid, -32002, "hermes-relay: task cannot be canceled")
                elif method in ("SendMessage", "SendStreamingMessage", "GetTask"):
                    out = rpc_error(rid, -32601, f"hermes-relay speaks A2A 0.3 method names; got v1 {method}")
                else:
                    out = rpc_error(rid, -32601, f"method not found: {method}")
        except RelayError as e:
            out = rpc_error(rid, -32603, str(e))
        except Exception as e:  # never a 500: a2a-go treats non-200 as a transport error
            out = rpc_error(rid, -32603, f"hermes-relay internal error: {type(e).__name__}: {e}")
        if out is not None:
            if "error" in out:
                note["error"] = out["error"]
            self._send(200, out)
        log(**note, stream=stream, status=200, latency_ms=int((time.monotonic() - t0) * 1000))


def serve(port=PORT, host="0.0.0.0"):
    srv = ThreadingHTTPServer((host, port), Handler)
    srv.daemon_threads = True
    return srv


if __name__ == "__main__":
    log(dir="start", hermes_url=HERMES_URL, port=PORT, stream_event=STREAM_EVENT, timeout_s=HERMES_TIMEOUT,
        token=bool(os.environ.get("HERMES_TOKEN", "").strip()), python=sys.version.split()[0])
    serve().serve_forever()
