#!/usr/bin/env python3
"""engine-team-log-poll.py: turn new team-log comments into closed-shape engine events.

Emits team_log_line, plus ask_raised for a needs-boss line; comment text is classified locally
and dropped. The cursor lives in the state dir. An open ask is cleared (withdrawn) only when its
comment is definitely gone (HTTP 404) or no longer says needs-boss; any other error keeps it.
What each open ask is about, for the engine panel, goes to a mode 600 file of its own
(engine-asks.json: a short masked title and its GitHub link), never into an event or the cursor.
Only the team's words become a title: a stranger's comment is marked as such, and a stranger's
issue title carries the author's login.
Test seams: ENGINE_TEAM_LOG_REPO, ENGINE_TEAM_LOG_ISSUE, ENGINE_TEAM_LOG_GH_TIMEOUT.
"""
import functools
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import unicodedata

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "lib"))
sys.path.append(os.path.join(HERE, "..", "hooks"))
import engine_emit  # noqa: E402

try:
    from log_redaction import clean as mask  # noqa: E402
except ImportError:
    mask = None  # no filter, no titles: text is never written unmasked

CURSOR = "engine-team-log-cursor.json"
TITLES = "engine-asks.json"
TITLE_MAX = 120
TEAM = {"OWNER", "MEMBER", "COLLABORATOR"}
LOGIN = re.compile(r"[A-Za-z0-9-]{1,39}(?:\[bot\])?")
ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)?|[@-_])")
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


def title_of(text):
    """*text* as one short printable line with secrets masked, or "" when it cannot be masked."""
    if mask is None:
        return ""
    # Escape codes and invisible characters go first, so none of them can split a key.
    text = ANSI.sub("", str(text))
    text = "".join(ch for ch in text if ch in "\n\t" or unicodedata.category(ch)[0] != "C")
    line = next((x for x in mask(text).splitlines() if x.strip(" \t:-\u2013\u2014*`")), "")
    return " ".join(line.split()).lstrip(" :-\u2013\u2014*`")[:TITLE_MAX].rstrip()


def about(repo, text, url):
    """The entry kept for one ask, or None when there is nothing to show."""
    title = title_of(text)
    if not title:
        return None
    link = re.compile(r"https://github\.com/%s/(?:issues|pull)/\d+(?:#issuecomment-\d+)?" % re.escape(repo), re.I)
    return {"title": title, "url": url if isinstance(url, str) and link.fullmatch(url) else None}


@functools.lru_cache(maxsize=None)
def own_login():
    """The account the engine runs as, or "" when GitHub does not say."""
    try:
        return gh(["api", "user", "--jq", ".login"]).strip().lower()
    except (RuntimeError, OSError, subprocess.SubprocessError):
        return ""


def login_of(item):
    login = (item.get("user") or {}).get("login")
    return login if isinstance(login, str) and LOGIN.fullmatch(login) else ""


def from_team(item):
    """A private org membership can hide from the association, so the engine's own account counts."""
    if item.get("author_association") in TEAM:
        return True
    login = login_of(item).lower()
    return bool(login) and login == own_login()


def about_comment(repo, comment):
    body = comment.get("body") or ""
    m = NEEDS_BOSS.search(body)
    if not m:
        return None
    if not from_team(comment):
        return {"outside": True}  # still counted, never quoted, listed last
    return about(repo, body[m.end():], comment.get("html_url"))


def about_issue(repo, issue):
    entry = about(repo, issue.get("title") or "", issue.get("html_url"))
    if entry and not from_team(issue):  # the team set the label; the words may be anyone's
        entry["by"] = login_of(issue) or "unknown author"
    return entry


def write_titles(sdir, c, seen):
    """Keep one entry per open ask: what this run saw, else what was there. A failure costs
    only the titles, never the poll."""
    path = os.path.join(sdir, TITLES)
    old = {}
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW)) as f:
            old = json.load(f)["asks"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    if not isinstance(old, dict):
        old = {}
    now = {}
    for ask_id in list(c["open_asks"]) + list(c.get("open_issue_asks", {})):
        entry = seen[ask_id] if ask_id in seen else old.get(ask_id)
        if entry:
            now[ask_id] = entry
    if now != old:
        try:
            engine_emit._write_atomic(path, {"asks": now}, ".asks-")
        except OSError:
            pass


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


def check_open_asks(repo, c, sdir, seen):
    cleared = False
    for ask_id, cid in list(c["open_asks"].items()):
        try:
            comment = json.loads(gh(["api", "repos/%s/issues/comments/%d" % (repo, cid)]))
            gone = not NEEDS_BOSS.search(comment.get("body", ""))
            if not gone:
                seen[ask_id] = about_comment(repo, comment)
        except NotFound:
            gone = True
        except (RuntimeError, subprocess.SubprocessError, ValueError):
            continue  # rate limit, 5xx, timeout, bad JSON: keep the ask and look again next tick
        if gone:
            engine_emit.emit("ask_cleared", {"ask_id": ask_id, "how": "withdrawn"}, sdir)
            del c["open_asks"][ask_id]
            cleared = True
    return cleared


def issue_asks(repo, c, sdir, seen):
    """Open issues labelled needs-boss are asks too: raise once, clear when closed or unlabelled.

    open_issue_asks is in the cursor only once a look-up has worked, so "none
    open" and "could not look" differ; open_issue_asks_at says when it last did."""
    try:  # REST, paginated: an ask past the first page is never mistaken for a closed one
        pages = json.loads(gh(["api", "--paginate", "--slurp",
                               "repos/%s/issues?labels=%s&state=open&per_page=100" % (repo, ISSUE_ASK_LABEL)]))
        rows = [r for page in pages for r in page if "pull_request" not in r]
    except (RuntimeError, subprocess.SubprocessError, ValueError, TypeError):
        return False  # lookup failed: leave the open set untouched, no clears on error
    now = {h16("issue:%d" % r["number"]): r["number"] for r in rows if isinstance(r.get("number"), int)}
    for r in rows:
        if isinstance(r.get("number"), int):
            seen[h16("issue:%d" % r["number"])] = about_issue(repo, r)
    changed = "open_issue_asks" not in c
    asks = c.setdefault("open_issue_asks", {})
    c["open_issue_asks_at"] = int(time.time())
    for aid, num in now.items():
        if aid not in asks:
            engine_emit.emit("ask_raised", {"ask_id": aid, "ask_kind": "other", "source": "issue_label",
                                            "discussion": None, "pr": None}, sdir)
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
    seen = {}
    for x in new:
        body = x.get("body") or ""
        actor, cat, disc, pr = classify(body)
        lid = h16(x["node_id"])
        engine_emit.emit("team_log_line", {"line_id": lid, "actor_role": actor, "category": cat,
                                           "discussion": disc, "pr": pr}, sdir)
        if NEEDS_BOSS.search(body):
            engine_emit.emit("ask_raised", {"ask_id": lid, "ask_kind": ask_kind(body), "source": "team_log",
                                            "discussion": disc, "pr": pr}, sdir)
            c["open_asks"][lid] = x["id"]
            seen[lid] = about_comment(repo, x)
        c["last_id"] = x["id"]
        write_cursor(cpath, c)
    # The cursor changes only when the source did: its mtime is the team_log age on the heartbeat.
    changed = check_open_asks(repo, c, sdir, seen)
    looked = c.get("open_issue_asks_at")
    changed = issue_asks(repo, c, sdir, seen) or changed
    if changed or first:
        write_cursor(cpath, c)
    elif c.get("open_issue_asks_at") != looked:
        was = os.stat(cpath)  # only the time of the look-up moved: the mtime stays
        write_cursor(cpath, c)
        os.utime(cpath, ns=(was.st_atime_ns, was.st_mtime_ns))
    write_titles(sdir, c, seen)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (engine_emit.EmitError, RuntimeError, OSError, ValueError, subprocess.SubprocessError) as e:
        print("engine-team-log-poll: %s" % e.__class__.__name__, file=sys.stderr)
        sys.exit(1)
