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
    {"id": 103, "node_id": "IC_kwDOaaa103", "body": "[11:00] team-lead: needs-boss — credential for D#12 expired"},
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
    assert "SECRETWORD" not in raw and "URL detection" not in raw  # only the ask carries text
    ev = events(state)
    assert [e["kind"] for e in ev] == ["team_log_line", "team_log_line", "team_log_line", "ask_raised"]
    a, b, c, ask = ev
    assert (a["actor_role"], a["category"], a["discussion"], a["pr"]) == ("executor", "starting", 12, 40)
    assert (b["actor_role"], b["category"], b["pr"]) == ("team-lead", "spawning", 40)
    assert (c["actor_role"], c["category"]) == ("team-lead", "needs_boss")
    want = hashlib.sha256(b"IC_kwDOaaa103").hexdigest()[:16]
    assert c["line_id"] == ask["ask_id"] == want
    assert (ask["ask_kind"], ask["source"], ask["discussion"]) == ("credential", "team_log", 12)
    assert ask["summary"] == "— credential for D#12 expired"[2:]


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


# ---- ask_raised.summary ----

def _asks(tmp_path, bodies):
    env, fixture, state = setup(tmp_path)
    fixture.write_text(json.dumps([{"id": 500 + i, "node_id": "IC_s%d" % i, "body": b} for i, b in enumerate(bodies)]))
    assert run(env).returncode == 0
    return [e for e in events(state) if e["kind"] == "ask_raised"], state


def test_summary_is_the_text_without_stamp_role_and_needs_boss(tmp_path):
    asks, state = _asks(tmp_path, [
        "[17:22] team-lead: needs-boss D#4 needs a package manager choice;\n  choices:\tnpm (recommended), pnpm,   bun"])
    assert asks[0]["summary"] == "D#4 needs a package manager choice; choices: npm (recommended), pnpm, bun"
    assert asks[0]["discussion"] == 4


def test_secrets_are_redacted_before_the_cut(tmp_path):
    tok = "ghp_" + "A" * 40
    # the token straddles the 300 boundary: cutting first would leave a partial token behind
    body = "[10:00] team-lead: needs-boss " + "x " * 148 + tok + " tail"
    asks, state = _asks(tmp_path, [body])
    s = asks[0]["summary"]
    assert len(s) <= 300 and "ghp_" not in s and "AAAA" not in s
    assert "ghp_" not in open(state / "engine-events.jsonl").read()


@pytest.mark.parametrize("secret", [
    "Bearer abcDEF123456.xyz", "token=" + "a1" * 20, "postgres://u:p@db.example/x", "eyJhbGciOi.eyJzdWIiOi.sigpart",
    "gho_" + "b" * 30, "ghs_" + "c" * 30, "ghu_" + "d" * 30, "github_pat_" + "e" * 30,
    "x-access-token:abcDEF123", "https://user:pw0rd@example.com/r", "sk-ant-api03-" + "f" * 30, "AKIA" + "G" * 16])
def test_each_secret_shape_is_redacted(tmp_path, secret):
    asks, _ = _asks(tmp_path, ["[10:00] team-lead: needs-boss use %s now" % secret])
    out = asks[0]["summary"]
    assert out.startswith("use ") and "[redacted]" in out
    assert secret not in out and "pw0rd" not in out and "abcDEF123" not in out and "a1a1a1" not in out


def test_summary_is_capped_at_300_characters(tmp_path):
    asks, _ = _asks(tmp_path, ["[10:00] team-lead: needs-boss " + "é" * 500])
    assert asks[0]["summary"] == "é" * 300
    asks, _ = _asks(_sub(tmp_path), ["[10:00] team-lead: needs-boss " + "\U0001f600" * 500])
    assert 0 < len(asks[0]["summary"]) <= 150  # astral characters count as two in JS: the cap holds there too


def test_summary_is_absent_when_nothing_is_left(tmp_path):
    asks, _ = _asks(tmp_path, ["[10:00] team-lead: needs-boss", "[10:01] team-lead: needs-boss  \n :"])
    assert len(asks) == 2 and all("summary" not in a for a in asks)


def test_issue_label_ask_summary_is_the_title_redacted_and_empty_title_omits_it(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text("[]")
    env["GH_ISSUES"] = json.dumps([{"number": 31, "title": "Pick a  host\nplease ghp_" + "Z" * 40},
                                   {"number": 33, "title": ""}])
    assert run(env).returncode == 0
    asks = [e for e in events(state) if e["kind"] == "ask_raised"]
    assert sorted(e.get("summary", "") for e in asks) == ["", "Pick a host please [redacted]"]


def _schema_ev(**extra):
    return dict({"v": 1, "seq": 0, "ts": "2026-11-16T15:00:00.000Z",
                 "engine_instance_id": "0b9b3a52-6c1e-4c53-9d5f-1f3f2a6f7a10", "kind": "ask_raised",
                 "ask_id": "0123456789abcdef", "ask_kind": "other", "source": "team_log"}, **extra)


def test_schema_accepts_300_rejects_301_line_breaks_and_empty():
    import sys
    sys.path.insert(0, os.path.join(ROOT, "scripts", "lib"))
    import engine_emit
    engine_emit.validate(_schema_ev(summary="a" * 300))
    engine_emit.validate(_schema_ev())
    for bad in ("a" * 301, "two\nlines", "cr\rhere", "", "ls\u2028x", "bidi\u202ex", "iso\u2066x", "zw\u200bx", "bom\ufeffx", "ctl\x07x"):
        with pytest.raises(engine_emit.EmitError):
            engine_emit.validate(_schema_ev(summary=bad))
    jsonschema = pytest.importorskip("jsonschema")
    v = jsonschema.Draft202012Validator(json.loads(json.dumps(engine_emit.load_schema()), object_pairs_hook=lambda kv: {k: (engine_emit.py_pattern(v) if k == "pattern" else v) for k, v in kv}))
    assert v.is_valid(_schema_ev(summary="a" * 300)) and not v.is_valid(_schema_ev(summary="a" * 301))
    assert not v.is_valid(_schema_ev(summary="x\ny"))
    assert not v.is_valid(_schema_ev(summary="bidi\u202ex")) and v.is_valid(_schema_ev(summary="caf\u00e9 ok"))


# ---- parity with the cloud runner's redaction (it drops an event its own redaction would change) ----

import sys  # noqa: E402

sys.path.insert(0, os.path.join(ROOT, "scripts", "lib"))
import runner_redact  # noqa: E402

RUNNER_SECRETS = [
    "-----BEGIN RSA PRIVATE KEY-----\nMIIEvQIBADANBgkq\nhkiG9w0BAQEFAASC\n-----END RSA PRIVATE KEY-----",
    "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkq",  # cut off: fails closed
    "DB_PASSWORD=hunter2", "API_KEY: hunter2 extra words", 'client_secret = "s3cr3t value"',
    "Authorization: Basic dXNlcjpwdw==", "sk_live_" + "a1B2" * 5, "sk-proj-" + "a1B2" * 8, "xoxp-1234567890-abcdefgh",
    "vcp_" + "a1B2" * 4, "fxat_" + "a1B2" * 4, "https://x.test/cb?access_token=abc123&x=1", "Zq" * 32, "GH_TOKEN=abcdef",
    "gh" + "p_" + "A" * 40, "sk-ant-api03-" + "z" * 30, "postgres://u:p@db.example/x", "eyJhbGciOi.eyJzdWIiOi.sigpart1",
]


@pytest.mark.parametrize("secret", RUNNER_SECRETS)
def test_summary_is_a_fixed_point_of_the_runners_redaction(tmp_path, secret):
    asks, _ = _asks(tmp_path, ["[10:00] team-lead: needs-boss before %s after" % secret])
    out = asks[0]["summary"]
    assert out == runner_redact.redact(out)  # the runner would not drop the event
    assert "[redacted]" in out and "[REDACTED]" not in out
    for frag in ("hunter2", "s3cr3t", "dXNlcjpwdw", "MIIEvQ", "abc123", "ZqZqZq", "abcdef", "sigpart", "pw0rd"):
        assert frag not in out


def test_runner_marker_and_shapes_are_the_runners():
    assert runner_redact.MARKER == "[redacted]"
    assert runner_redact.redact("GH_TOKEN=abc") == "GH_TOKEN=[redacted]"
    assert runner_redact.redact("x " * 3 + "Zq" * 32).endswith("[redacted]")


def test_shapes_file_matches_the_runner_source_when_available():
    src = os.environ.get("RUNNER_REDACT_TS")
    if not src or not os.path.exists(src):
        pytest.skip("set RUNNER_REDACT_TS to a copy of runner-protocol/src/redact.ts (named .mts)")
    gen = os.path.join(ROOT, "scripts", "lib", "gen-runner-redaction-shapes.mts")
    r = subprocess.run(["node", "--experimental-strip-types", gen, src], capture_output=True, text=True)
    assert r.returncode == 0 and json.loads(r.stdout) == runner_redact.SHAPES


def test_bidi_zero_width_and_format_characters_are_removed(tmp_path):
    body = "[10:00] team-lead: needs-boss pay ‮evil‬ ⁦x⁩ a​b‏c﻿d­e ⁠f"
    asks, _ = _asks(tmp_path, [body])
    s = asks[0]["summary"]
    assert s == "pay evil x abcde f"
    import unicodedata
    assert not [c for c in s if unicodedata.category(c) == "Cf"]


def test_a_secret_split_by_a_zero_width_character_is_still_redacted(tmp_path):
    asks, _ = _asks(tmp_path, ["[10:00] team-lead: needs-boss use gh​p_" + "A" * 40 + " now"])
    assert asks[0]["summary"] == "use [redacted] now"


def test_a_lone_surrogate_is_replaced_not_raised(tmp_path):
    env, fixture, state = setup(tmp_path)
    fixture.write_text('[{"id": 700, "node_id": "IC_sur", "body": "[10:00] team-lead: needs-boss bad \\ud800 text"}]')
    r = run(env)
    assert r.returncode == 0 and "Traceback" not in r.stderr
    ask = [e for e in events(state) if e["kind"] == "ask_raised"][0]
    assert ask["summary"] == "bad � text"


def test_emitter_enforces_min_length_directly():
    import engine_emit
    s = {"type": "string", "minLength": 2, "maxLength": 3}
    assert engine_emit._check("ab", s, {}) is None
    assert engine_emit._check("a", s, {}) == "wrong length"
    assert engine_emit._check("abcd", s, {}) == "wrong length"
