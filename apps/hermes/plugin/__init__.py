"""pr-review: Hermes plugin for the PR review workflow (collect -> review -> publish, journaled).

Installed by the Sandbox's init container into $HERMES_HOME/plugins/pr-review/ (HERMES_HOME=/opt/data in the
official image) and enabled by `plugins.enabled: [pr-review]` in the managed config /etc/hermes/config.yaml.
All tools are in the toolset `pr_review`; `platform_toolsets.a2a: [pr_review, no_mcp]` makes them the only
tools of inbound A2A sessions.
"""
import json
import logging
import os
import threading

from . import core

TOOLSET = "pr_review"
logger = logging.getLogger(__name__)
_wf = None
_wf_lock = threading.Lock()


def _workflow():
    global _wf
    with _wf_lock:
        if _wf is None:
            _wf = core.Workflow()
        return _wf


def _write_loaded_marker(tools):
    """Evidence for the checks (verify.sh): which process registered which tools (no secrets)."""
    d = os.path.dirname(os.environ.get("PR_REVIEW_JOURNAL_DIR", "/opt/data/pr-review/journal").rstrip("/"))
    try:
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "loaded.json"), "w", encoding="utf-8") as f:
            json.dump({"at": core.now(), "proc": core.PROC_ID, "pid": os.getpid(), "toolset": TOOLSET,
                       "tools": tools, "bridge_url": os.environ.get("PR_BRIDGE_URL", ""),
                       "bridge_token_set": bool(os.environ.get("PR_BRIDGE_TOKEN", "").strip())}, f)
    except OSError as e:
        logger.warning("pr-review: could not write loaded.json: %s", e)


def register(ctx):
    handlers = core.make_handlers(_workflow)
    done = []
    for name, schema in core.SCHEMAS.items():
        if ctx.register_tool(name=name, toolset=TOOLSET, schema=schema, handler=handlers[name]) is not False:
            done.append(name)
    _write_loaded_marker(done)
    # WARNING level: agent.log keeps WARNING+ without HERMES_PLUGINS_DEBUG, so this line is evidence in the logs.
    logger.warning("pr-review: registered tools %s in toolset %s (proc %s)", ",".join(done), TOOLSET, core.PROC_ID)
