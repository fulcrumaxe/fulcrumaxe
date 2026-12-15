#!/usr/bin/env python3
"""engine-team-log-poll.py: turn new team-log comments into closed-shape engine events.

Emits team_log_line, plus ask_raised for a needs-boss line. Comment text is classified locally and
dropped, except the optional one-line, secret-redacted, 300-character `summary` on ask_raised. The cursor lives in the state dir. An open ask is cleared (withdrawn) only when its
comment is definitely gone (HTTP 404) or no longer says needs-boss; any other error keeps it.
Test seams: ENGINE_TEAM_LOG_REPO, ENGINE_TEAM_LOG_ISSUE, ENGINE_TEAM_LOG_GH_TIMEOUT.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import unicodedata

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib"))
import engine_emit  # noqa: E402

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
from fx_engine.redaction import redact  # noqa: E402
import runner_redact  # noqa: E402

CURSOR = "engine-team-log-cursor.json"
FIRST_RUN_MAX = 100
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
LINE = re.compile(r"^\s*\[\d{1,2}:\d{2}\]\s+([A-Za-z][A-Za-z-]*?)(?:-\d+)?\s*:")
ROLES = {r for r in json.load(open(engine_emit.SCHEMA_PATH))["$defs"]["role"]["enum"] if r != "other"}
# The token as a whole word, any case: "needs-boss", "NEEDS-BOSS", "needs_boss". Prose like "needs boss approval" is not an ask.
NEEDS_BOSS = re.compile(r"(?<![\w-])needs[-_]boss(?![\w-])", re.I)
ISSUE_ASK_LABEL = "needs-boss"
CATEGORIES = [("needs_boss", NEEDS_BOSS.pattern), ("blocked", r"\bblock"), ("merged", r"\bmerged\b"),
              ("spawning", r"\bspawn"), ("heartbeat", r"heartbeat"), ("activated", r"\bactivated\b"),
              ("starting", r"\bstart(?:ed|ing)\b|\bimplementing\b")]
ASK_KINDS = [("credential", r"credential|token|auth|secret"), ("budget", r"budget|usage|\bcap\b"),
             ("merge_blocked", r"merge"), ("review_blocked", r"review"),
             ("owner_decision", r"decision|owner|approve|approval")]


SUMMARY_MAX = 300
# Beyond fx_engine.redaction (which wants 36+ char tokens): shorter prefixed tokens, URL credentials, x-access-token.
# Beyond the runner's shapes: shorter prefixed tokens, URL credentials, x-access-token, AWS secrets. They use the runner's marker.
EXTRA_SECRETS = [re.compile(p, re.I) for p in (
    r"(?:github_pat|gh[pousr])_[A-Za-z0-9_]{10,}", r"x-access-token\s*:\s*\S+", r"(?<=://)[^\s/@]+@",
    r"sk-ant-[A-Za-z0-9_-]{8,}", r"\b(?:AKIA|ASIA)[0-9A-Z]{12,}", r"(?:aws_secret_access_key|secret_access_key)\s*[=:]\s*\S+")]
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]")


def _clean_chars(text):
    """Control and line-separator characters become spaces; format characters (bidi marks, zero-width, BOM, soft
    hyphen: category Cf) are removed, so they cannot reorder what a reader sees or split a token from the
    redaction; a lone surrogate (category Cs) becomes U+FFFD."""
    out = []
    for ch in CONTROL.sub(" ", text):
        cat = unicodedata.category(ch)
        out.append("" if cat == "Cf" else "\ufffd" if cat == "Cs" else ch)
    return "".join(out)


def _redact(t):
    t = redact(t).replace("[REDACTED]", runner_redact.MARKER)
    for rx in EXTRA_SECRETS:
        t = rx.sub(runner_redact.MARKER, t)
    return runner_redact.redact(t)


def summarize(text):
    """One safe line from free text: characters cleaned, whitespace collapsed, secrets redacted, then cut, then redacted
    again so the result is a fixed point of the runner's redaction (the runner drops an event it would change)."""
    t = _redact(" ".join(_clean_chars(text).split()))
    for _ in range(4):
        t = t[:SUMMARY_MAX]
        while len(t.encode("utf-16-le")) > 2 * SUMMARY_MAX:  # a JS length check must agree
            t = t[:-1]
        t = t.strip()
        again = runner_redact.redact(t)
        if again == t:
            return t or None
        t = again
    return None  # would not settle: send nothing rather than something the runner drops


def ask_summary(body):
    """The ask's text minus the [hh:mm] stamp, the role prefix and the needs-boss token."""
    m = LINE.match(body)
    text = NEEDS_BOSS.sub(" ", body[m.end():] if m else body)
    return summarize(text.lstrip(" \t\r\n:;,.-\u2013\u2014"))


NotFound = type("NotFound", (RuntimeError,), {})  # gh answered HTTP 404: definitely gone


def gh(args):
    r = subprocess.run(["gh"] + args, capture_output=True, text=True,
                       timeout=int(os.environ.get("ENGINE_TEAM_LOG_GH_TIMEOUT") or 120))
    if r.returncode != 0:
        raise (NotFound if "HTTP 404" in r.stderr else RuntimeError)("gh failed")
    return r.stdout


def classify(body):
    m = LINE.match(body)
    who = m.group(1).lower() if m else ""
    actor = who if who in ROLES else ("team-lead" if who in ("team-lead", "main") else "other")
    low = body.lower()
    cat = next((c for c, p in CATEGORIES if re.search(p, low)), "other")
    d = re.search(r"(?:\bD#|\bDiscussion #)(\d+)", body)
    p = re.search(r"\bPR ?#(\d+)", body)
    return actor, cat, int(d.group(1)) if d else None, int(p.group(1)) if p else None


def ask_kind(body):
    low = body.lower()
    return next((k for k, p in ASK_KINDS if re.search(p, low)), "other")


def h16(node_id):
    return hashlib.sha256(node_id.encode()).hexdigest()[:16]


def read_cursor(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd) as f:
            c = json.load(f)
        if isinstance(c.get("last_id"), int) and isinstance(c.get("open_asks"), dict):
            return c
    except (OSError, ValueError):
        pass
    return None


def write_cursor(path, c):
    engine_emit._write_atomic(path, c, ".cursor-")  # removes its temp file if the write fails


def locate():
    repo = os.environ.get("ENGINE_TEAM_LOG_REPO")
    if not repo:
        repo = subprocess.run(["bash", "-c", 'source "$1/scripts/lib/repo-resolve.sh" && _resolve_repo', "_", ROOT],
                              capture_output=True, text=True).stdout.strip()
    issue = os.environ.get("ENGINE_TEAM_LOG_ISSUE")
    if not issue and repo:
        issue = gh(["issue", "list", "--repo", repo, "--label", "team-log", "--state", "open", "--limit", "50",
                    "--json", "number", "--jq", "sort_by(.number) | reverse | .[0].number"]).strip()
    if not repo or not issue.isdigit():
        raise RuntimeError("no team-log issue")
    return repo, int(issue)


def check_open_asks(repo, c, sdir):
    cleared = False
    for ask_id, cid in list(c["open_asks"].items()):
        try:
            body = json.loads(gh(["api", "repos/%s/issues/comments/%d" % (repo, cid)])).get("body", "")
            gone = not NEEDS_BOSS.search(body)
        except NotFound:
            gone = True
        except (RuntimeError, subprocess.SubprocessError, ValueError):
            continue  # rate limit, 5xx, timeout, bad JSON: keep the ask and look again next tick
        if gone:
            engine_emit.emit("ask_cleared", {"ask_id": ask_id, "how": "withdrawn"}, sdir)
            del c["open_asks"][ask_id]
            cleared = True
    return cleared


def issue_asks(repo, c, sdir):
    """Open issues labelled needs-boss are asks too: raise once, clear when closed or unlabelled."""
    asks = c.setdefault("open_issue_asks", {})
    try:  # REST, paginated: an ask past the first page is never mistaken for a closed one
        pages = json.loads(gh(["api", "--paginate", "--slurp",
                               "repos/%s/issues?labels=%s&state=open&per_page=100" % (repo, ISSUE_ASK_LABEL)]))
        rows = [r for page in pages for r in page if "pull_request" not in r]
    except (RuntimeError, subprocess.SubprocessError, ValueError, TypeError):
        return False  # lookup failed: leave the open set untouched, no clears on error
    now = {h16("issue:%d" % r["number"]): r["number"] for r in rows if isinstance(r.get("number"), int)}
    titles = {h16("issue:%d" % r["number"]): r.get("title") for r in rows if isinstance(r.get("number"), int)}
    changed = False
    for aid, num in now.items():
        if aid not in asks:
            engine_emit.emit("ask_raised", {"ask_id": aid, "ask_kind": "other", "source": "issue_label",
                                            "discussion": None, "pr": None,
                                            "summary": summarize(titles[aid]) if isinstance(titles[aid], str) else None}, sdir)
            asks[aid] = num
            changed = True
    for aid in [a for a in asks if a not in now]:
        engine_emit.emit("ask_cleared", {"ask_id": aid, "how": "answered_github"}, sdir)
        del asks[aid]
        changed = True
    return changed


def main():
    sdir = engine_emit.state_dir()
    os.makedirs(sdir, mode=0o700, exist_ok=True)
    cpath = os.path.join(sdir, CURSOR)
    repo, issue = locate()
    c = read_cursor(cpath)
    first = c is None or c.get("issue") != issue
    if first:
        c = {"issue": issue, "last_id": 0, "open_asks": {}}
    comments = json.loads(gh(["api", "--paginate", "--slurp", "repos/%s/issues/%d/comments?per_page=100" % (repo, issue)]))
    flat = sorted((x for page in comments for x in page), key=lambda x: x["id"])
    new = [x for x in flat if x["id"] > c["last_id"]]
    if first:
        new = new[-FIRST_RUN_MAX:]
    for x in new:
        body = x.get("body") or ""
        actor, cat, disc, pr = classify(body)
        lid = h16(x["node_id"])
        engine_emit.emit("team_log_line", {"line_id": lid, "actor_role": actor, "category": cat,
                                           "discussion": disc, "pr": pr}, sdir)
        if NEEDS_BOSS.search(body):
            engine_emit.emit("ask_raised", {"ask_id": lid, "ask_kind": ask_kind(body), "source": "team_log",
                                            "discussion": disc, "pr": pr, "summary": ask_summary(body)}, sdir)
            c["open_asks"][lid] = x["id"]
        c["last_id"] = x["id"]
        write_cursor(cpath, c)
    # The cursor changes only when the source did: its mtime is the team_log age on the heartbeat.
    changed = check_open_asks(repo, c, sdir)
    changed = issue_asks(repo, c, sdir) or changed
    if changed or first:
        write_cursor(cpath, c)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (engine_emit.EmitError, RuntimeError, OSError, ValueError, subprocess.SubprocessError) as e:
        print("engine-team-log-poll: %s" % e.__class__.__name__, file=sys.stderr)
        sys.exit(1)
