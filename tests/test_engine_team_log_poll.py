"""engine-team-log-poll.py against a stubbed `gh` and three team-log comment shapes."""
import hashlib
import json
import os
import stat
import subprocess

import pytest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
POLL = os.path.join(ROOT, "scripts", "engine-team-log-poll.py")

GH_STUB = """#!/usr/bin/env bash
# Serves comments from $GH_FIXTURE (a JSON list); never touches the network.
case "$*" in
  *"labels=needs-boss"*)
    [ -n "$GH_ISSUES_ERR" ] && { echo "gh: $GH_ISSUES_ERR" >&2; exit 1; }
    python3 -c 'import json,sys; print(json.dumps([json.loads(sys.argv[1])]))' "${GH_ISSUES:-[]}" ;;
  *"api user"*) [ -n "$GH_ME" ] && echo "$GH_ME" || exit 1 ;;
  *"--slurp"*) python3 -c 'import json,sys; print(json.dumps([json.load(open(sys.argv[1]))]))' "$GH_FIXTURE" ;;
  *"issues/comments/"*)
    if [ -n "$GH_COMMENT_ERR" ]; then
      [ "$GH_COMMENT_ERR" = "timeout" ] && sleep 5
      echo "gh: $GH_COMMENT_ERR" >&2; exit 1
    fi
    id="${@: -1}"; id="${id##*/}"
    python3 -c 'import json,sys
for c in json.load(open(sys.argv[1])):
    if str(c["id"]) == sys.argv[2]:
        print(json.dumps(c)); sys.exit(0)
print("gh: Not Found (HTTP 404)", file=sys.stderr); sys.exit(1)' "$GH_FIXTURE" "$id" ;;
  *) exit 1 ;;
esac
"""

COMMENTS = [
    {"id": 101, "node_id": "IC_kwDOaaa101",
     "body": "[10:01] executor-3: started — implementing URL detection for D#12 (PR #40) SECRETWORD"},
    {"id": 102, "node_id": "IC_kwDOaaa102", "body": "[10:30] team-lead: spawning code-reviewer for PR #40"},
    {"id": 103, "node_id": "IC_kwDOaaa103", "author_association": "MEMBER", "body": "[11:00] team-lead: needs-boss — credential for D#12 expired"},
]


def setup(tmp_path):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    gh = bindir / "gh"
    gh.write_text(GH_STUB)
    gh.chmod(0o755)
    fixture = tmp_path / "comments.json"
    fixture.write_text(json.dumps(COMMENTS))
    state = tmp_path / "state"
    env = dict(os.environ, PATH="%s:%s" % (bindir, os.environ["PATH"]), GH_FIXTURE=str(fixture),
               AUTONOMOUS_TEAM_STATE_DIR=str(state), ENGINE_TEAM_LOG_REPO="o/r", ENGINE_TEAM_LOG_ISSUE="9")
    return env, fixture, state


def run(env):
    return subprocess.run(["python3", POLL], env=env, capture_output=True, text=True)


def events(state):
    return [json.loads(x) for x in open(state / "engine-events.jsonl").read().splitlines()]


def test_comment_shapes_become_closed_events_with_no_text(tmp_path):
    env, _, state = setup(tmp_path)
    assert run(env).returncode == 0
    raw = open(state / "engine-events.jsonl").read()
    assert "SECRETWORD" not in raw and "URL detection" not in raw and "credential for" not in raw
    ev = events(state)
    assert [e["kind"] for e in ev] == ["team_log_line", "team_log_line", "team_log_line", "ask_raised"]
    a, b, c, ask = ev
    assert (a["actor_role"], a["category"], a["discussion"], a["pr"]) == ("executor", "starting", 12, 40)
    assert (b["actor_role"], b["category"], b["pr"]) == ("team-lead", "spawning", 40)
    assert (c["actor_role"], c["category"]) == ("team-lead", "needs_boss")
    want = hashlib.sha256(b"IC_kwDOaaa103").hexdigest()[:16]
    assert c["line_id"] == ask["ask_id"] == want
    assert (ask["ask_kind"], ask["source"], ask["discussion"]) == ("credential", "team_log", 12)


def test_second_run_with_the_same_cursor_emits_nothing_and_leaves_the_cursor_alone(tmp_path):
    env, _, state = setup(tmp_path)
    run(env)
    cursor = state / "engine-team-log-cursor.json"
    before = (cursor.stat().st_mtime_ns, len(events(state)))
    assert run(env).returncode == 0
    assert (cursor.stat().st_mtime_ns, len(events(state))) == before
    assert stat.S_IMODE(cursor.stat().st_mode) == 0o600


def test_only_new_comments_are_emitted_later(tmp_path):
    env, fixture, state = setup(tmp_path)
    run(env)
    fixture.write_text(json.dumps(COMMENTS + [
        {"id": 104, "node_id": "IC_kwDOaaa104", "body": "[12:00] executor-3: merged PR #40"}]))
    run(env)
    last = events(state)[-1]
    assert (last["kind"], last["category"], last["pr"]) == ("team_log_line", "merged", 40)
    assert len(events(state)) == 5


def test_a_withdrawn_ask_is_cleared(tmp_path):
    env, fixture, state = setup(tmp_path)
    run(env)
    fixture.write_text(json.dumps(COMMENTS[:2]))
    assert run(env).returncode == 0
    last = events(state)[-1]
    assert last["kind"] == "ask_cleared" and last["how"] == "withdrawn"
    assert last["ask_id"] == hashlib.sha256(b"IC_kwDOaaa103").hexdigest()[:16]
    run(env)
    assert len(events(state)) == 5  # cleared once


@pytest.mark.parametrize("err", ["API rate limit exceeded (HTTP 403)", "API rate limit exceeded (HTTP 429)",
                                 "Bad Gateway (HTTP 502)", "timeout"])
def test_a_gh_error_other_than_404_keeps_the_ask(tmp_path, err):
    env, fixture, state = setup(tmp_path)
    run(env)
    before = len(events(state))
    r = run(dict(env, GH_COMMENT_ERR=err, ENGINE_TEAM_LOG_GH_TIMEOUT="1"))
    assert r.returncode == 0 and "Traceback" not in r.stderr
    assert len(events(state)) == before  # no ask_cleared
    assert json.load(open(state / "engine-team-log-cursor.json"))["open_asks"]
    run(env)  # the next healthy tick still sees the ask and does not clear it
    assert len(events(state)) == before


def test_a_404_clears_the_ask_but_a_changed_body_does_too(tmp_path):
    env, fixture, state = setup(tmp_path)
    run(env)
    run(dict(env, GH_COMMENT_ERR="Not Found (HTTP 404)"))
    assert events(state)[-1]["kind"] == "ask_cleared"
    env, fixture, state = setup(_sub(tmp_path))
    run(env)
    edited = [dict(c) for c in COMMENTS]
    edited[2]["body"] = "[11:00] team-lead: resolved, credential for D#12 replaced"
    fixture.write_text(json.dumps(edited))
    run(env)
    assert events(state)[-1]["kind"] == "ask_cleared"


def test_write_cursor_leaves_no_temp_file_when_the_write_fails(tmp_path, monkeypatch):
    import importlib.util
    spec = importlib.util.spec_from_file_location("poll", POLL)
    poll = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(poll)
    with pytest.raises(TypeError):
        poll.write_cursor(str(tmp_path / "cursor.json"), {"bad": object()})
    assert os.listdir(tmp_path) == []


def _sub(tmp_path):
    (tmp_path / "b").mkdir()
    return tmp_path / "b"


def test_ask_match_is_case_and_underscore_tolerant(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text(json.dumps([
        {"id": 201, "node_id": "IC_x201", "body": "[10:00] team-lead: NEEDS-BOSS approve the merge of PR #5"},
        {"id": 202, "node_id": "IC_x202", "body": "[10:01] team-lead: needs_boss decision on D#7"}]))
    assert run(env).returncode == 0
    asks = [e for e in events(state) if e["kind"] == "ask_raised"]
    assert len(asks) == 2 and all(a["source"] == "team_log" for a in asks)
    assert run(env).returncode == 0  # second tick: still exactly one per ask
    assert len([e for e in events(state) if e["kind"] == "ask_raised"]) == 2


def test_labelled_issue_raises_once_and_clears_on_close(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text("[]")
    env["GH_ISSUES"] = '[{"number": 31}, {"number": 32, "pull_request": {}}]'
    assert run(env).returncode == 0 and run(env).returncode == 0
    asks = [e for e in events(state) if e["kind"] == "ask_raised"]
    assert len(asks) == 1 and asks[0]["source"] == "issue_label"
    env["GH_ISSUES"] = "[]"
    assert run(env).returncode == 0
    cleared = [e for e in events(state) if e["kind"] == "ask_cleared"]
    assert len(cleared) == 1 and cleared[0]["ask_id"] == asks[0]["ask_id"] and cleared[0]["how"] == "answered_github"


def test_prose_needs_boss_raises_nothing(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text(json.dumps([
        {"id": 301, "node_id": "IC_y301", "body": "[10:00] team-lead: this needs boss approval, maybe"},
        {"id": 302, "node_id": "IC_y302", "body": "[10:01] team-lead: see the needs-bossy notes"}]))
    assert run(env).returncode == 0
    assert [e for e in events(state) if e["kind"] == "ask_raised"] == []


def test_issue_lookup_error_clears_nothing(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text("[]")
    env["GH_ISSUES"] = '[{"number": 31}]'
    assert run(env).returncode == 0
    env["GH_ISSUES_ERR"] = "HTTP 502"
    assert run(env).returncode == 0
    assert [e for e in events(state) if e["kind"] == "ask_cleared"] == []


def test_a_failed_issue_lookup_does_not_read_as_none_open(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text("[]")
    cursor = state / "engine-team-log-cursor.json"
    env["GH_ISSUES_ERR"] = "HTTP 502"
    assert run(env).returncode == 0
    assert "open_issue_asks" not in json.load(open(cursor))
    env["GH_ISSUES_ERR"] = ""
    assert run(env).returncode == 0
    assert json.load(open(cursor))["open_issue_asks"] == {}
    # A later failure keeps what was last known, with the time of that look-up.
    known = dict(json.load(open(cursor)), open_issue_asks_at=5)
    cursor.write_text(json.dumps(known))
    env["GH_ISSUES_ERR"] = "HTTP 502"
    assert run(env).returncode == 0
    assert json.load(open(cursor)) == known
    env["GH_ISSUES_ERR"] = ""
    before = cursor.stat().st_mtime_ns
    assert run(env).returncode == 0
    assert json.load(open(cursor))["open_issue_asks_at"] > 5
    assert cursor.stat().st_mtime_ns == before


def titles(state):
    return json.load(open(state / "engine-asks.json"))["asks"]


FAKE = "ghp_" + "A1b2C3d4" * 5
URL = "https://github.com/o/r/issues/9#issuecomment-%d"


def test_each_open_ask_keeps_a_short_masked_title_outside_the_events(tmp_path):
    env, fixture, state = setup(tmp_path)
    split = FAKE[:6] + "\x1b[0m\u200b" + FAKE[6:]
    fixture.write_text(json.dumps([
        {"id": 301, "node_id": "IC_t301", "author_association": "OWNER", "html_url": URL % 301,
         "body": "[10:00] team-lead: needs-boss \u2014 \x1b[31mWHICHPLAN\x07 " + split + " " + "y" * 300 + "\nsecond line"},
        {"id": 302, "node_id": "IC_t302", "author_association": "COLLABORATOR",
         "html_url": "https://evil.example/o/r/issues/9",
         "body": "[10:01] team-lead: needs-boss:\n\nPICKAHOST today"}]))
    env["GH_ISSUES"] = json.dumps([{"number": 31, "title": "ISSUETITLE\r\nmore", "author_association": "MEMBER",
                                    "html_url": "https://github.com/o/r/issues/31"}])
    assert run(env).returncode == 0
    first, second, third = (titles(state)[h] for h in (
        _h("IC_t301"), _h("IC_t302"), _h("issue:31")))
    assert first["title"].startswith("WHICHPLAN ") and first["url"] == URL % 301
    assert len(first["title"]) <= 120 and "second line" not in first["title"]
    assert "A1b2C3d4" not in first["title"] and "\x1b" not in first["title"]
    assert second == {"title": "PICKAHOST today", "url": None}
    assert third == {"title": "ISSUETITLE", "url": "https://github.com/o/r/issues/31"}
    assert stat.S_IMODE((state / "engine-asks.json").stat().st_mode) == 0o600
    for name in ("engine-events.jsonl", "engine-team-log-cursor.json"):
        raw = (state / name).read_text()
        assert not any(w in raw for w in ("WHICHPLAN", "PICKAHOST", "ISSUETITLE", "A1b2C3d4"))


def _h(node_id):
    return hashlib.sha256(node_id.encode()).hexdigest()[:16]


def test_a_withdrawn_ask_leaves_the_titles_and_an_older_cursor_gets_them(tmp_path):
    env, fixture, state = setup(tmp_path)
    run(env)
    assert list(titles(state).values())[0]["title"] == "credential for D#12 expired"
    (state / "engine-asks.json").unlink()  # as after an update: the ask is open, no file yet
    assert run(dict(env, GH_COMMENT_ERR="Bad Gateway (HTTP 502)")).returncode == 0
    assert not (state / "engine-asks.json").exists()
    assert run(env).returncode == 0
    assert list(titles(state)) == [_h("IC_kwDOaaa103")]
    (state / "engine-asks.json").write_text("{half")
    assert run(env).returncode == 0 and list(titles(state)) == [_h("IC_kwDOaaa103")]
    fixture.write_text(json.dumps(COMMENTS[:2]))
    assert run(env).returncode == 0
    assert titles(state) == {}


@pytest.mark.parametrize("association", ["NONE", "CONTRIBUTOR", None])
def test_a_strangers_words_are_counted_and_never_quoted(tmp_path, association):
    env, fixture, state = setup(tmp_path)
    comment = {"id": 401, "node_id": "IC_s401", "user": {"login": "mallory"}, "body": "needs-boss STRANGERTEXT"}
    if association:
        comment["author_association"] = association
    fixture.write_text(json.dumps([comment]))
    env["GH_ME"] = "engine-bot"
    env["GH_ISSUES"] = json.dumps([{"number": 31, "title": "Odd title", "user": {"login": "mallory"},
                                    "author_association": "NONE"}])
    assert run(env).returncode == 0
    assert titles(state)[_h("IC_s401")] == {"outside": True}
    assert titles(state)[_h("issue:31")] == {"title": "Odd title", "url": None, "by": "mallory"}
    assert "STRANGERTEXT" not in (state / "engine-asks.json").read_text()
    assert len([e for e in events(state) if e["kind"] == "ask_raised"]) == 2


@pytest.mark.parametrize("association", ["NONE", "CONTRIBUTOR"])
def test_the_engines_own_account_is_quoted_whatever_the_association_says(tmp_path, association):
    env, fixture, state = setup(tmp_path)
    fixture.write_text(json.dumps([{"id": 402, "node_id": "IC_s402", "author_association": association,
                                    "user": {"login": "Engine-Bot"}, "body": "needs-boss OWNWORDS"}]))
    assert run(dict(env, GH_ME="engine-bot")).returncode == 0
    assert titles(state)[_h("IC_s402")]["title"] == "OWNWORDS"
