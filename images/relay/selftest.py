#!/usr/bin/env python3
"""Offline self-test of relay.py against a fake Hermes (A2A 1.0). Run by tests/check-components.sh (python3 images/relay/selftest.py) or in the image:
   docker run --rm --entrypoint python IMAGE /app/selftest.py
Prints PASS/FAIL lines and exits non-zero on any FAIL. No network beyond 127.0.0.1."""
import contextlib, io, json, os, secrets, sys, threading, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
TOKEN = "fake-relay-" + secrets.token_hex(16)        # generated per run, never a real token
CALLER = "fake-caller-" + secrets.token_hex(8)
os.environ["HERMES_TOKEN"] = TOKEN
import relay  # noqa: E402

SEEN, TASKS = [], {}


class FakeHermes(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        SEEN.append({"method": req["method"], "a2a": self.headers.get("A2A-Version"),
                     "auth": self.headers.get("Authorization"), "params": req["params"]})
        if self.headers.get("Authorization") != "Bearer " + TOKEN:
            res = {"jsonrpc": "2.0", "id": req["id"], "error": {"code": -32001, "message": "not trusted"}}
        elif req["method"] == "SendMessage":
            m = req["params"]["message"]
            prompt = m["parts"][0]["text"]
            tid = "t-%d" % len(SEEN)
            if "slow" in prompt:          # no text in the blocking reply -> relay must poll GetTask
                TASKS[tid] = {"id": tid, "contextId": m["contextId"], "status": {"state": "TASK_STATE_COMPLETED",
                              "message": {"role": "ROLE_AGENT", "parts": [{"text": "ready after poll"}]}}}
                task = {"id": tid, "contextId": m["contextId"], "status": {"state": "TASK_STATE_WORKING"}}
            else:
                task = {"id": tid, "contextId": m["contextId"], "status": {"state": "TASK_STATE_COMPLETED",
                        "message": {"role": "ROLE_AGENT", "parts": [{"text": "ready ctx=" + m["contextId"]}]}}}
                TASKS[tid] = task
            res = {"jsonrpc": "2.0", "id": req["id"], "result": {"task": task}}
        elif req["method"] == "GetTask":
            res = {"jsonrpc": "2.0", "id": req["id"], "result": TASKS.get(req["params"]["id"], {})}
        else:
            res = {"jsonrpc": "2.0", "id": req["id"], "error": {"code": -32601, "message": "nope"}}
        data = json.dumps(res).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def start(srv):
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1]


FAILS = 0


def ok(name, cond):
    global FAILS
    print(("PASS: " if cond else "FAIL: ") + name)
    FAILS += 0 if cond else 1


def post(port, method, params, raw=False):
    body = json.dumps({"jsonrpc": "2.0", "id": "st-1", "method": method, "params": params}).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}/", data=body, method="POST",
                                 headers={"Content-Type": "application/json", "Authorization": "Bearer " + CALLER})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
        return (r.status, r.headers.get("Content-Type"), data) if raw else (r.status, json.loads(data))


def msg(text, ctx="ctx-1"):
    return {"message": {"kind": "message", "messageId": "m-1", "role": "user", "contextId": ctx,
                        "parts": [{"kind": "text", "text": text}]}, "configuration": {"blocking": True}}


def main():
    hport = start(ThreadingHTTPServer(("127.0.0.1", 0), FakeHermes))
    relay.HERMES_URL, relay.POLL_S = f"http://127.0.0.1:{hport}/", 0.1
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rport = start(relay.serve(0, "127.0.0.1"))
        cards = [urllib.request.urlopen(f"http://127.0.0.1:{rport}{p}", timeout=5) for p in relay.CARD_PATHS]
        card_docs = [json.loads(c.read()) for c in cards]
        s1, r1 = post(rport, "message/send", msg("Reply with one word: ready"))
        s2, ct2, raw2 = post(rport, "message/stream", msg("stream please", "ctx-2"), raw=True)
        relay.STREAM_EVENT = "status"
        s2b, ct2b, raw2b = post(rport, "message/stream", msg("stream please", "ctx-2b"), raw=True)
        relay.STREAM_EVENT = "task"
        s3, r3 = post(rport, "message/send", msg("slow one", "ctx-3"))
        s4, r4 = post(rport, "tasks/get", {"id": r1["result"]["id"]})
        s5, r5 = post(rport, "SendMessage", {})
        s6, r6 = post(rport, "no/such", {})
        os.environ["HERMES_TOKEN"] = "wrong"
        s7, r7 = post(rport, "message/send", msg("x", "ctx-7"))
        os.environ["HERMES_TOKEN"] = TOKEN
    logs = buf.getvalue()
    ok("card served on both well-known paths", all(c.status == 200 for c in cards) and card_docs[0]["protocolVersion"] == "0.3.0")
    t = r1["result"]
    ok("message/send -> HTTP 200, Task kind=task state=completed", s1 == 200 and t["kind"] == "task" and t["status"]["state"] == "completed")
    ok("reply text in status.message and artifacts", t["status"]["message"]["parts"][0]["text"].startswith("ready")
       and t["artifacts"][0]["parts"][0]["text"].startswith("ready") and t["status"]["message"]["role"] == "agent")
    ok("contextId forwarded to Hermes and echoed", t["contextId"] == "ctx-1" and "ctx=ctx-1" in t["status"]["message"]["parts"][0]["text"])
    up = SEEN[0]
    ok("upstream SendMessage, A2A-Version 1.0, ROLE_USER, blocking, relay token (not caller's)",
       up["method"] == "SendMessage" and up["a2a"] == "1.0" and up["params"]["message"]["role"] == "ROLE_USER"
       and up["params"]["configuration"]["blocking"] is True and up["auth"] == "Bearer " + TOKEN)
    ev = [l for l in raw2.decode().splitlines() if l.startswith("data: ")]
    e = json.loads(ev[0][6:])["result"] if ev else {}
    ok("message/stream -> text/event-stream, exactly one event, a completed Task", s2 == 200 and ct2.startswith("text/event-stream")
       and len(ev) == 1 and e.get("kind") == "task" and e["status"]["state"] == "completed")
    evb = [l for l in raw2b.decode().splitlines() if l.startswith("data: ")]
    eb = json.loads(evb[0][6:])["result"] if evb else {}
    ok("RELAY_STREAM_EVENT=status -> one status-update final:true with the reply", len(evb) == 1 and eb.get("kind") == "status-update"
       and eb.get("final") is True and eb["status"]["message"]["parts"][0]["text"].startswith("ready"))
    ok("GetTask fallback when the blocking reply has no text", r3["result"]["status"]["state"] == "completed"
       and r3["result"]["status"]["message"]["parts"][0]["text"] == "ready after poll" and any(x["method"] == "GetTask" for x in SEEN))
    ok("tasks/get -> converted Task", s4 == 200 and r4["result"]["status"]["state"] == "completed")
    ok("v1 method name and unknown method -> JSON-RPC error with HTTP 200", s5 == 200 and r5["error"]["code"] == -32601 and s6 == 200 and "error" in r6)
    ok("Hermes rejection -> Task state failed with the reason (HTTP 200)", s7 == 200 and r7["result"]["status"]["state"] == "failed"
       and "not trusted" in r7["result"]["status"]["message"]["parts"][0]["text"])
    lines = [json.loads(l) for l in logs.splitlines() if l.startswith("{")]
    ok("log lines carry method, a2a_version, path, status, latency", any(l.get("method") == "message/send" and "latency_ms" in l
       and "status" in l and "path" in l and "a2a_version" in l for l in lines))
    ok("token never logged (neither relay's nor caller's)", TOKEN not in logs and CALLER not in logs)
    print(f"SELFTEST: {FAILS} FAIL")
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
