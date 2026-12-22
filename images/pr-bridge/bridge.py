#!/usr/bin/env python3
"""pr-bridge (stdlib only, no LLM): the only component with the GitHub token.

  GET  /healthz                         200 ok (no auth)
  POST /collect  {pr, commit_id?}       PR metadata + per-file numbered patch (three-dot diff base...commit) +
                                        commentable RIGHT-side lines + already_published (marker check)
  POST /publish  {pr, commit_id, event, summary, findings[]}
                                        event must be COMMENT (anything else: 422, no GitHub call). Exactly once
                                        per commit: under a lock, list the PR's reviews and skip when the hidden
                                        marker <!-- hermes-review commit:<sha> --> exists; else POST one review
                                        with comments[] (path, line, side RIGHT) for findings on diff lines and
                                        the rest in the body. A 422 on the comments retries once body-only (a 422
                                        creates nothing). A POST is never retried after a timeout or 5xx: the
                                        publish returns status "unknown" (502) and the next attempt's marker
                                        check decides (marker found -> already_published, else one POST).
  POST /control  {polling?, min_pr?}    start/pause the trigger (starts paused when POLL_START_PAUSED=1); min_pr:
                                        ignore older PRs (kept for compatibility; unused here: 0)
  POST /trigger  {pr, force}            one poll pass now for that PR; force re-sends even when reviewed
  GET  /status                          trigger state (no secrets)
All but /healthz need "Authorization: Bearer <internal token>" (BRIDGE_TOKEN_FILE).
Trigger: every POLL_S, list open PRs; for each head commit without a marker review, send ONE A2A task
(legacy JSON-RPC message/send, what kagent 0.10.7's controller speaks) to KAGENT_A2A_URL. One task in flight at a
time; failed/unfinished commits are re-sent after RETRY_S, at most MAX_ATTEMPTS times (polling backstop).
Logs: one JSON line per event on stdout; the token is never logged (only method, path, status, ms).
"""
import hmac
import http.client
import json
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
SEVERITIES = ("critical", "high", "medium", "low", "info")
MARKER = "<!-- hermes-review commit:{sha} -->"
TASK = ("PR review task from the operator's review pipeline.\n"
        "repo: {repo}\npr: {pr}\ncommit_id: {sha}\n\n"
        "Run the pr-review workflow with your pr_review tools: first call pr_review_collect with pr={pr} and "
        "commit_id=\"{sha}\", then do what the 'next' field of each tool result says (review the change by the "
        "review guide, pr_review_save_review, then pr_review_publish). Finish with one line: the final status "
        "and the review URL.")


def iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def log(**kv):
    print(json.dumps({"ts": iso(), **kv}, separators=(",", ":"), default=str), flush=True)


def read_secret(path):
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


class Config:
    def __init__(self, env=None):
        e = os.environ if env is None else env
        self.repo = e.get("GITHUB_REPO", "").strip()
        self.api = e.get("GITHUB_API", "https://api.github.com").rstrip("/")
        self.token_file = e.get("GITHUB_TOKEN_FILE", "/var/run/github/token")
        self.bridge_token_file = e.get("BRIDGE_TOKEN_FILE", "/var/run/bridge/token")
        self.kagent_url = e.get("KAGENT_A2A_URL",
                                "http://kagent-controller.kagent.svc.cluster.local:8083/api/a2a/kagent/hermes-review/")
        self.poll_s = float(e.get("POLL_S", "60"))
        self.retry_s = float(e.get("RETRY_S", "60"))
        self.max_attempts = int(e.get("MAX_ATTEMPTS", "8"))
        self.a2a_timeout = float(e.get("A2A_TIMEOUT", "1500"))
        self.polling = e.get("POLL_START_PAUSED", "1").lower() not in ("1", "true", "yes")
        self.port = int(e.get("PORT", "8080"))
        self.max_patch_chars = int(e.get("MAX_PATCH_CHARS", "60000"))
        self.gh_timeout = float(e.get("GITHUB_TIMEOUT", "30"))
        # Which PRs the trigger reviews: every open PR whose number is >= min_pr (set via /control), except
        # PRs labelled SKIP_LABEL (default "no-check", case-insensitive), drafts (until ready for review) and
        # spike05/* heads. SKIP_LABEL set to "" or whitespace only: the trigger refuses to poll (fail closed).
        self.skip_label = e.get("SKIP_LABEL", "no-check").strip()
        self.min_pr = int(e.get("MIN_PR", "0"))


class GitHubError(Exception):
    def __init__(self, status, msg):
        super().__init__(f"GitHub HTTP {status}: {msg}")
        self.status = status


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):      # never carry the token to another URL
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


class GitHub:
    def __init__(self, cfg):
        self.cfg = cfg
        self.calls = 0

    def request(self, method, path, body=None):
        url = path if path.startswith("http") else self.cfg.api + path
        if not url.startswith(self.cfg.api + "/"):
            raise GitHubError(0, "refusing a URL outside the GitHub API origin")
        short = url[len(self.cfg.api):]
        data = json.dumps(body).encode() if body is not None else None
        hdr = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "hermes-pr-bridge", "Authorization": "Bearer " + read_secret(self.cfg.token_file)}
        if data is not None:
            hdr["Content-Type"] = "application/json"
        last = None
        retry = method == "GET"       # only idempotent GETs are retried; a POST is sent at most once
        for attempt in range(3):
            t0 = time.monotonic()
            self.calls += 1
            try:
                with _OPENER.open(urllib.request.Request(url, data=data, method=method, headers=hdr),
                                  timeout=self.cfg.gh_timeout) as r:
                    raw, status, link = r.read(), r.status, r.headers.get("Link", "")
            except urllib.error.HTTPError as e:
                raw, status, link = e.read(), e.code, ""
            except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
                # HTTPException: IncompleteRead, BadStatusLine, ... (not OSError): same as a network error
                log(event="github", method=method, path=short, status="error", error=str(e)[:200])
                last = e
                if not retry:
                    raise GitHubError(0, f"network error (not retried): {e}")
                time.sleep(2 * (attempt + 1))
                continue
            log(event="github", method=method, path=short, status=status, ms=int((time.monotonic() - t0) * 1000))
            if status >= 500 and retry and attempt < 2:
                time.sleep(2 * (attempt + 1))
                continue
            try:
                doc = json.loads(raw) if raw else None
            except ValueError:
                doc = raw[:300].decode(errors="replace")
            if status >= 300:             # 3xx: a refused redirect (_NoRedirect), not a success
                msg = doc.get("message", "") if isinstance(doc, dict) else str(doc)
                errs = json.dumps(doc.get("errors"))[:300] if isinstance(doc, dict) and doc.get("errors") else ""
                raise GitHubError(status, f"{msg} {errs}".strip())
            return doc, link
        raise GitHubError(0, f"network error: {last}")

    def get_all(self, path, max_pages=10):
        items, url = [], path
        for _ in range(max_pages):
            doc, link = self.request("GET", url)
            items.extend(doc if isinstance(doc, list) else [])
            m = re.search(r'<([^>]+)>;\s*rel="next"', link or "")
            if not m:
                break
            url = m.group(1)
        return items


def parse_patch(patch):
    """-> (numbered patch text, sorted RIGHT-side line numbers that can carry a review comment)."""
    out, right, new_ln = [], set(), None
    for line in (patch or "").splitlines():
        m = HUNK_RE.match(line)
        if m:
            new_ln = int(m.group(1))
            out.append(line)
        elif new_ln is None or line.startswith("\\"):
            out.append(line)
        elif line.startswith("-"):
            out.append(f"{'':>5} {line}")
        else:                                   # '+' or context ' ' -> a line of the new file
            out.append(f"{new_ln:>5} {line}")
            right.add(new_ln)
            new_ln += 1
    return "\n".join(out), sorted(right)


def _clean(text, limit):
    # Model text must not be able to forge or close our hidden marker.
    return str(text or "").replace("<!--", "&lt;!--").replace("-->", "--&gt;").strip()[:limit]


def fmt_comment(f):
    s = f"**[{f['severity'].upper()}]** {_clean(f.get('title'), 200)}".rstrip()
    if f.get("issue"):
        s += "\n\n" + _clean(f["issue"], 1500)
    return s + "\n\n**Suggested change:** " + _clean(f["suggestion"], 2000)


def render_body(sha, summary, body_findings, n_comments):
    lines = ["## Hermes PR review (advisory)", "", _clean(summary, 4000) or "(no summary)", ""]
    if body_findings:
        lines += ["### Findings" + (" not on a diff line" if n_comments else ""), ""]
        for f in body_findings:
            lines.append(f"- **[{f['severity'].upper()}]** `{_clean(f['file'], 300)}:{f['line']}` "
                         f"{_clean(f.get('title'), 200)} — Suggested change: {_clean(f['suggestion'], 1500)}")
        lines.append("")
    lines += [f"_{n_comments} line comment(s) attached. This bot only comments: it never approves, requests "
              f"changes, merges or pushes. Commit `{sha[:12]}`._", "", MARKER.format(sha=sha)]
    return "\n".join(lines)


def norm_findings(findings):
    out = []
    for f in findings or []:
        if not isinstance(f, dict):
            continue
        try:
            line = int(f.get("line"))
        except (TypeError, ValueError):
            continue
        sev = str(f.get("severity") or "info").lower()
        out.append({"file": str(f.get("file") or ""), "line": line, "severity": sev if sev in SEVERITIES else "info",
                    "title": str(f.get("title") or ""), "issue": str(f.get("issue") or ""),
                    "suggestion": str(f.get("suggestion") or "")})
    return out


class Bridge:
    def __init__(self, cfg, gh=None, a2a_send=None):
        self.cfg = cfg
        self.gh = gh or GitHub(cfg)
        self.a2a_send = a2a_send or self._a2a_send
        self.publish_lock = threading.Lock()
        self.lock = threading.Lock()
        self.state = {}          # sha -> {pr, attempts, last_try, done, results[]}
        self.inflight = None     # sha of the task being sent
        self.wake = threading.Event()
        self.threads = []
        self._label_warned = False
        self.skipped = {}        # pr -> {sha, reason}; logged once per (pr, sha, reason)
        self._skip_logged = set()

    @property
    def repo(self):
        return self.cfg.repo

    # ---------------------------------------------------------------- GitHub side
    def marker_reviews(self, pr, sha):
        m = MARKER.format(sha=sha)
        return [r for r in self.gh.get_all(f"/repos/{self.repo}/pulls/{pr}/reviews?per_page=100")
                if m in (r.get("body") or "")]

    def pr_diff(self, pr, sha=None):
        pull, _ = self.gh.request("GET", f"/repos/{self.repo}/pulls/{pr}")
        head = pull["head"]["sha"]
        sha = sha or head
        cmp, _ = self.gh.request("GET", f"/repos/{self.repo}/compare/{pull['base']['sha']}...{sha}")
        files, commentable, budget, truncated = [], {}, self.cfg.max_patch_chars, False
        for f in cmp.get("files") or []:
            numbered, right = parse_patch(f.get("patch") or "")
            commentable[f["filename"]] = right
            if len(numbered) > budget:
                numbered, truncated = numbered[:max(budget, 0)] + "\n[... patch truncated ...]", True
            budget -= len(numbered)
            files.append({"filename": f["filename"], "status": f.get("status"), "additions": f.get("additions"),
                          "deletions": f.get("deletions"), "numbered_patch": numbered})
        return pull, sha, head, files, commentable, truncated

    def collect(self, pr, sha=None):
        pull, sha, head, files, commentable, truncated = self.pr_diff(pr, sha)
        return {"repo": self.repo, "pr": pr, "commit_id": sha, "head_sha": head, "is_head": sha == head,
                "title": pull.get("title"), "body": pull.get("body") or "", "author": (pull.get("user") or {}).get("login"),
                "base_ref": pull["base"]["ref"], "html_url": pull.get("html_url"), "state": pull.get("state"),
                "files": files, "commentable": commentable, "truncated": truncated,
                "already_published": bool(self.marker_reviews(pr, sha))}

    def publish(self, pr, sha, event, summary, findings):
        """-> (http status, dict). event must be COMMENT; exactly one marker review per commit."""
        if str(event or "").upper() != "COMMENT":
            log(event="publish_rejected", pr=pr, sha=sha, requested_event=str(event)[:20], github_calls=0)
            return 422, {"error": "only event COMMENT is allowed; this bot never approves or requests changes",
                         "github_calls": 0}
        findings = norm_findings(findings)
        with self.publish_lock:
            existing = self.marker_reviews(pr, sha)
            if existing:
                r = existing[0]
                log(event="publish_skipped_marker", pr=pr, sha=sha, review_id=r.get("id"), reviews_with_marker=len(existing))
                return 200, {"status": "already_published", "review_id": r.get("id"), "html_url": r.get("html_url"),
                             "reviews_with_marker": len(existing)}
            _, _, _, _, commentable, _ = self.pr_diff(pr, sha)
            comments, body_f = [], []
            for f in findings:
                if f["line"] in (commentable.get(f["file"]) or []):
                    comments.append({"path": f["file"], "line": f["line"], "side": "RIGHT", "body": fmt_comment(f)})
                else:
                    body_f.append(f)
            req = {"commit_id": sha, "event": "COMMENT", "body": render_body(sha, summary, body_f, len(comments)),
                   "comments": comments}
            fallback = False
            try:
                doc, _ = self.gh.request("POST", f"/repos/{self.repo}/pulls/{pr}/reviews", req)
            except GitHubError as e:
                if e.status != 422 or not comments:
                    return self._publish_error(pr, sha, e)
                log(event="publish_retry_body_only", pr=pr, sha=sha, error=str(e)[:300])
                fallback, comments = True, []
                req.update(comments=[], body=render_body(sha, summary, findings, 0))
                try:
                    doc, _ = self.gh.request("POST", f"/repos/{self.repo}/pulls/{pr}/reviews", req)
                except GitHubError as e2:
                    return self._publish_error(pr, sha, e2)
            log(event="published", pr=pr, sha=sha, review_id=doc.get("id"), state=doc.get("state"),
                line_comments=len(comments), body_findings=len(findings) - len(comments), fallback=fallback)
            return 200, {"status": "published", "review_id": doc.get("id"), "html_url": doc.get("html_url"),
                         "state": doc.get("state"), "line_comments": len(comments),
                         "body_findings": len(findings) - len(comments), "fallback_body_only": fallback}

    @staticmethod
    def _publish_error(pr, sha, e):
        """A POST that timed out or got a 5xx may have created the review: report "unknown" (no retry here);
        the next publish attempt's marker check decides. Other errors (4xx) are "failed"."""
        status = "unknown" if e.status == 0 or e.status >= 500 else "failed"
        log(event="publish_" + status, pr=pr, sha=sha, error=str(e)[:300])
        return 502, {"status": status, "error": str(e)[:300]}

    # ---------------------------------------------------------------- trigger side
    def _a2a_send(self, text, context_id):
        body = {"jsonrpc": "2.0", "id": "pr-bridge-" + uuid.uuid4().hex[:8], "method": "message/send",
                "params": {"message": {"kind": "message", "messageId": str(uuid.uuid4()), "role": "user",
                                       "contextId": context_id, "parts": [{"kind": "text", "text": text}]},
                           "configuration": {"blocking": True, "acceptedOutputModes": ["text"]}}}
        req = urllib.request.Request(self.cfg.kagent_url, data=json.dumps(body).encode(), method="POST",
                                     headers={"Content-Type": "application/json", "Accept": "application/json"})
        with urllib.request.urlopen(req, timeout=self.cfg.a2a_timeout) as r:
            doc = json.loads(r.read() or b"{}")
        if doc.get("error") is not None:
            return "error", json.dumps(doc["error"])[:400]
        res = doc.get("result") or {}
        texts = [p.get("text") for a in res.get("artifacts") or [] for p in a.get("parts") or [] if p.get("text")]
        if not texts:
            texts = [p.get("text") for p in ((res.get("status") or {}).get("message") or {}).get("parts") or []
                     if p.get("text")]
        if not texts and res.get("kind") == "message":
            texts = [p.get("text") for p in res.get("parts") or [] if p.get("text")]
        return (res.get("status") or {}).get("state") or res.get("kind") or "unknown", " ".join(texts)

    def _send(self, pr, sha, st, forced):
        attempt = st["attempts"]
        ctx = f"prr-{pr}-{sha[:12]}-a{attempt}-{int(time.time())}"
        log(event="task_sent", pr=pr, sha=sha, attempt=attempt, forced=forced, context_id=ctx)
        t0 = time.monotonic()
        try:
            state, reply = self.a2a_send(TASK.format(repo=self.repo, pr=pr, sha=sha), ctx)
        except Exception as e:  # noqa: BLE001 - timeout, refused, HTTP error
            state, reply = "error", f"{type(e).__name__}: {e}"[:400]
        secs = int(time.monotonic() - t0)
        try:
            done = bool(self.marker_reviews(pr, sha))
        except GitHubError as e:
            done = False
            log(event="marker_check_failed", pr=pr, sha=sha, error=str(e)[:200])
        st["results"].append({"attempt": attempt, "state": state, "seconds": secs, "reviewed": done})
        st["done"] = st["done"] or done
        log(event="task_result", pr=pr, sha=sha, attempt=attempt, forced=forced, state=state, seconds=secs,
            reviewed=done, reply=(reply or "")[:400])
        with self.lock:
            self.inflight = None
        self.wake.set()

    def poll_once(self, only_pr=None, force=False):
        actions = []
        if not self.cfg.skip_label:       # fail closed: a bad config must never silently drop the opt-out
            if not self._label_warned:
                self._label_warned = True
                log(event="poll_refused", reason="SKIP_LABEL is empty; refusing to poll (set it, e.g. no-check)")
            return [{"action": "refused", "reason": "SKIP_LABEL empty"}]
        pulls = self.gh.get_all(f"/repos/{self.repo}/pulls?state=open&per_page=100", max_pages=10)
        if len(pulls) >= 1000:
            log(event="pulls_cap_hit", count=len(pulls), note="only the first 1000 open PRs are polled")
        skip = self.cfg.skip_label.lower()
        seen = set()
        for p in pulls:
            pr, sha = p["number"], p["head"]["sha"]
            if only_pr is not None and pr != only_pr:
                continue
            if pr < self.cfg.min_pr:
                continue
            seen.add(pr)
            labels = {str((x or {}).get("name") or "").strip().lower() for x in (p.get("labels") or [])}
            ref = str((p.get("head") or {}).get("ref") or "")
            reason = ("no_check" if skip in labels else "draft" if p.get("draft") is True
                      else "spike05" if ref.startswith("spike05/") else None)
            if reason:                    # no state for a skipped head: once it is eligible, it is reviewed once
                self.skipped[pr] = {"sha": sha, "reason": reason}
                if (pr, sha, reason) not in self._skip_logged:
                    self._skip_logged.add((pr, sha, reason))
                    log(event=f"skipped_{reason}", pr=pr, sha=sha)
                continue
            self.skipped.pop(pr, None)
            st = self.state.setdefault(sha, {"pr": pr, "attempts": 0, "last_try": 0.0, "done": False, "results": []})
            if not st["done"] and self.marker_reviews(pr, sha):
                st["done"] = True
                log(event="already_reviewed", pr=pr, sha=sha)
            if not force:
                if st["done"]:
                    continue
                if st["attempts"] >= self.cfg.max_attempts:
                    actions.append({"pr": pr, "sha": sha, "action": "gave_up"})
                    continue
                if time.time() - st["last_try"] < self.cfg.retry_s:
                    actions.append({"pr": pr, "sha": sha, "action": "backoff"})
                    continue
            with self.lock:
                if self.inflight is not None:
                    actions.append({"pr": pr, "sha": sha, "action": "busy", "inflight": self.inflight})
                    continue
                self.inflight = sha
                st["attempts"] += 1
                st["last_try"] = time.time()
            t = threading.Thread(target=self._send, args=(pr, sha, st, force), daemon=True)
            self.threads.append(t)
            t.start()
            actions.append({"pr": pr, "sha": sha, "action": "sent", "attempt": st["attempts"], "forced": force})
        if only_pr is None:
            for pr in [k for k in self.skipped if k not in seen]:
                self.skipped.pop(pr, None)
        return actions

    def loop(self):
        while True:
            if self.cfg.polling:
                try:
                    acts = self.poll_once()
                    if any(a["action"] not in ("backoff", "refused") for a in acts):
                        log(event="poll", actions=acts)
                except Exception as e:  # noqa: BLE001
                    log(event="poll_error", error=f"{type(e).__name__}: {e}"[:300])
            self.wake.wait(self.cfg.poll_s)
            self.wake.clear()

    def status(self):
        with self.lock:
            return {"repo": self.repo, "polling": self.cfg.polling, "inflight": self.inflight,
                    "skip_label": self.cfg.skip_label, "min_pr": self.cfg.min_pr,
                    "skipped": {str(k): dict(v) for k, v in self.skipped.items()},
                    "commits": {s: {k: v for k, v in st.items()} for s, st in self.state.items()}}


def make_handler(bridge):
    class Handler(BaseHTTPRequestHandler):
        server_version = "pr-bridge/1.0"
        protocol_version = "HTTP/1.0"

        def log_message(self, *a):
            pass

        def _send(self, code, obj):
            data = json.dumps(obj, default=str).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _authed(self):
            got = self.headers.get("Authorization", "")
            try:
                want = "Bearer " + read_secret(bridge.cfg.bridge_token_file)
            except OSError:
                return False
            return len(want) > 7 + 15 and hmac.compare_digest(got.encode(), want.encode())

        def _body(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n > 2_000_000:
                raise ValueError("body too large")
            doc = json.loads(self.rfile.read(n) or b"{}")
            if not isinstance(doc, dict):
                raise ValueError("body must be a JSON object")
            return doc

        def do_GET(self):
            path = urllib.parse.urlparse(self.path).path
            if path == "/healthz":
                return self._send(200, {"ok": True})
            if not self._authed():
                return self._send(401, {"error": "unauthorized"})
            if path == "/status":
                return self._send(200, bridge.status())
            return self._send(404, {"error": "not found"})

        def do_POST(self):
            path = urllib.parse.urlparse(self.path).path
            t0 = time.monotonic()
            if not self._authed():
                log(event="http", path=path, status=401)
                return self._send(401, {"error": "unauthorized"})
            code, out = 500, {"error": "internal"}
            try:
                b = self._body()
                if path in ("/collect", "/publish", "/trigger"):
                    pr = int(b.get("pr"))
                    if pr < 1:
                        raise ValueError("pr must be positive")
                sha = str(b.get("commit_id") or "").lower() or None
                if sha is not None and not SHA_RE.match(sha):
                    raise ValueError("commit_id must be a 40-character hex SHA")
                if path == "/collect":
                    code, out = 200, bridge.collect(pr, sha)
                elif path == "/publish":
                    if sha is None:
                        raise ValueError("commit_id is required")
                    code, out = bridge.publish(pr, sha, b.get("event"), b.get("summary"), b.get("findings"))
                elif path == "/control":
                    if "min_pr" in b:
                        bridge.cfg.min_pr = int(b["min_pr"])
                    if "polling" in b:
                        bridge.cfg.polling = bool(b["polling"])
                    bridge.wake.set()
                    log(event="control", polling=bridge.cfg.polling, min_pr=bridge.cfg.min_pr)
                    code, out = 200, {"polling": bridge.cfg.polling, "min_pr": bridge.cfg.min_pr}
                elif path == "/trigger":
                    code, out = 200, {"actions": bridge.poll_once(only_pr=pr, force=bool(b.get("force")))}
                    log(event="trigger", pr=pr, force=bool(b.get("force")), actions=out["actions"])
                else:
                    code, out = 404, {"error": "not found"}
            except (ValueError, TypeError) as e:
                code, out = 400, {"error": str(e)[:200]}
            except GitHubError as e:
                code, out = 502, {"error": str(e)[:300]}
            except Exception as e:  # noqa: BLE001
                code, out = 500, {"error": f"{type(e).__name__}: {e}"[:300]}
            log(event="http", path=path, status=code, ms=int((time.monotonic() - t0) * 1000))
            return self._send(code, out)
    return Handler


def serve(bridge, host="0.0.0.0", port=None):
    srv = ThreadingHTTPServer((host, port if port is not None else bridge.cfg.port), make_handler(bridge))
    srv.daemon_threads = True
    return srv


def main():
    cfg = Config()
    if not REPO_RE.match(cfg.repo):
        raise SystemExit("GITHUB_REPO must be owner/name")
    b = Bridge(cfg)
    log(event="start", repo=cfg.repo, api=cfg.api, kagent_url=cfg.kagent_url, poll_s=cfg.poll_s, polling=cfg.polling,
        retry_s=cfg.retry_s, max_attempts=cfg.max_attempts, skip_label=cfg.skip_label, token_file_present=os.path.exists(cfg.token_file))
    threading.Thread(target=b.loop, daemon=True).start()
    serve(b).serve_forever()


if __name__ == "__main__":
    main()
