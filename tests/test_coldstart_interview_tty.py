#!/usr/bin/env python3
"""The coldstart interview, typed through a real pseudo terminal.

Every question must reach the person, and answers.json must hold exactly what
was typed (or the manifest default when Enter is pressed). Run directly:
python3 tests/test_coldstart_interview_tty.py
(pytest runs the same thing as one test.)

No network, no gh, no claude: only the interview beat and harness.sh run, with
a scratch state folder.
"""
import json
import os
import pty
import select
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FLOW = os.path.join(ROOT, "scripts", "lib", "coldstart-halt-flow.sh")
with open(os.path.join(ROOT, "scripts", "coldstart-interview", "questions.json")) as fh:
    TOPICS = {t["id"]: t["questions"] for t in json.load(fh)["topics"]}
ASKED = [(t, q) for t in ("identity", "stack", "deploy", "autonomy", "mission")
         for q in TOPICS[t]]

FAILED = []


def check(name, ok, detail=""):
    print("  %s: %s%s" % ("PASS" if ok else "FAIL", name, "" if ok else " -- " + detail))
    if not ok:
        FAILED.append(name)


def on_terminal(state, script, args, lines_for, todo):
    """Run a bash script on a pty, answering each question of `todo` in turn.
    A prompt past the end of `todo` stops the run, as a person who leaves does."""
    env = dict(os.environ, AUTONOMOUS_TEAM_STATE_DIR=state, TERM="dumb")
    for name in ("COLDSTART_AGENT_DRIVEN", "COLDSTART_HALT_NONINTERACTIVE"):
        env.pop(name, None)
    # A stand-in gh: logged in only when GH_STUB_LOGIN is set.
    stubs = os.path.join(state, "stubs")
    os.makedirs(stubs, exist_ok=True)
    with open(os.path.join(stubs, "gh"), "w") as fh:
        fh.write('#!/bin/sh\n[ "$1 $2" = "api user" ] && [ -n "$GH_STUB_LOGIN" ] '
                 '&& echo "$GH_STUB_LOGIN" && exit 0\nexit 1\n')
    os.chmod(os.path.join(stubs, "gh"), 0o755)
    env["PATH"] = stubs + os.pathsep + env["PATH"]
    master, slave = pty.openpty()
    proc = subprocess.Popen(["bash", "-c", script, FLOW, *args], stdin=slave,
                            stdout=slave, stderr=slave, env=env,
                            start_new_session=True)
    os.close(slave)
    out, seen, pending, todo, left = b"", 0, [], list(todo), False
    deadline = time.time() + 120
    while time.time() < deadline:
        if select.select([master], [], [], 0.2)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        # A prompt ends in "]: "; answer each one once.
        at = out.find(b"]: ", seen)
        if at < 0:
            if proc.poll() is not None and not select.select([master], [], [], 0)[0]:
                break
            continue
        seen = at + 3
        if not pending:
            if not todo:
                left = True
                break
            pending = list(lines_for(todo.pop(0)[1]["id"]))
        line = pending.pop(0)
        # Ctrl-D is a key of its own, without Enter.
        os.write(master, line.encode() + (b"" if line == "\x04" else b"\r"))
    if proc.poll() is None:
        try:
            proc.wait(timeout=0 if left else 20)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    os.close(master)
    return proc.returncode, out.decode(errors="replace"), len(todo)


def stored(state, session):
    path = os.path.join(state, "coldstart", session, "answers.json")
    if not os.path.exists(path):
        return {}
    with open(path) as fh:
        return json.load(fh).get("topics", {})


def interview(lines_for):
    """Run the interview beat; lines_for(question_id) gives what is typed."""
    with tempfile.TemporaryDirectory() as state:
        rc, out, left = on_terminal(
            state, 'source "$0"; _coldstart_halt_interview proj tty-test new /tmp/none',
            [], lines_for, ASKED)
        return rc, out, stored(state, "tty-test"), left


def compare(name, topics, want):
    wrong = ["%s.%s typed %r, stored %r" % (t, q["id"], want(q), topics.get(t, {}).get(q["id"]))
             for t, q in ASKED if str(topics.get(t, {}).get(q["id"])) != want(q)]
    check(name, not wrong, "; ".join(wrong[:4]) + (" (%d in all)" % len(wrong) if wrong else ""))


def typed(qid):
    return "octo-person" if qid == "boss_github_username" else "typed %s value" % qid


# What a two-repository install writes; the interview speaks to none of it.
INSTALLED = {
    "repo": "acme/plans", "discussion_repo": "acme/plans", "code_repo": "acme/code",
    "code_default_branch": "trunk", "pr_plane_default": "code", "code_branch_prefix": "fx/",
    "code_copy": True, "cloud_bridge": {"operate": False},
    "tests": {"command": ["sh", "-c", "make test"]},
    "gates": {"auto_merge": False, "allow_claude_spawn": False},
    "dials": {"sandbox.modify": {"level": 1, "ceiling": 1, "directives": []},
              "agent.spawn": {"level": 1, "ceiling": 2, "directives": ["kept"]}},
}
FLOW_RUN = 'source "$0"; coldstart_halt_flow "$1" proj existing'


def project(folder, config):
    os.makedirs(os.path.join(folder, ".autonomous-team"))
    path = os.path.join(folder, ".autonomous-team", "config.json")
    with open(path, "w") as fh:
        json.dump(config, fh)
    return path


def read(path):
    with open(path) as fh:
        return fh.read()


def lost(before, after, where=""):
    """Keys of `before` whose value is not the same in `after`, the answered ones aside."""
    answered = (".gates.security_review", ".gates.human_approval_before_merge", ".dials.agent.spawn.level")
    if isinstance(before, dict) and isinstance(after, dict):
        return [w for k, v in before.items() for w in lost(v, after.get(k), where + "." + k)]
    return [] if before == after or where in answered else [where]


# Everything the interview speaks to, set more strictly than its defaults.
STRICT = dict(
    INSTALLED,
    boss_github_username="octo-person",
    project={"name": "kept-name"},
    gates={"security_review": True, "human_approval_before_merge": True},
    dials={"agent.spawn": {"level": 1, "ceiling": 5, "directives": []},
           "merge.fast-path": {"level": 1, "ceiling": 5, "directives": []}},
    active_roles=["executor"],
)


def registry(state, first):
    """The dial registry of `state` as text, after running `first` against it."""
    code = (first + "\nfrom fx_engine.dial_registry import list_directives; import json; "
            "print(json.dumps([[d['class'], d['level'], len(d['directives'])] for d in list_directives()]))")
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return subprocess.run([sys.executable, "-c", code], cwd=root, capture_output=True, text=True,
                          env=dict(os.environ, AUTONOMOUS_TEAM_STATE_DIR=state), check=True).stdout


def looser_answers(qid):
    return [{"agent_spawn_level": "5", "security_review_required": "no"}.get(qid, "")]


def main():
    """Every case in turn; returns the exit code."""
    FAILED.clear()
    print("every question answered with its own value")
    rc, out, topics, left = interview(lambda qid: [typed(qid)])
    check("the interview ends with 0", rc == 0, "rc %s: %s" % (rc, out[-400:]))
    check("every question was asked", left == 0, "%d never asked" % left)
    compare("answers.json holds what was typed", topics, lambda q: typed(q["id"]))

    print("Enter on every question")
    rc, out, topics, left = interview(
        lambda qid: ["", "octo-person"] if qid == "boss_github_username" else [""])
    check("the interview ends with 0", rc == 0, "rc %s: %s" % (rc, out[-400:]))
    check("every question was asked", left == 0, "%d never asked" % left)
    check("an empty login with no gh is asked again", out.count("This one is needed") == 1,
          str(out.count("This one is needed")))
    compare("answers.json holds the defaults", topics,
            lambda q: "proj" if q["id"] == "project_name"
            else "octo-person" if q["id"] == "boss_github_username" else str(q.get("default", "")))

    print("the account gh is logged in with is offered")
    os.environ["GH_STUB_LOGIN"] = "gh-person"
    rc, out, topics, left = interview(lambda qid: [""])
    del os.environ["GH_STUB_LOGIN"]
    check("it is shown as the default", "[gh-person]" in out, out[-600:])
    check("and Enter takes it", rc == 0 and left == 0
          and topics.get("identity", {}).get("boss_github_username") == "gh-person",
          "rc %s: %r" % (rc, topics.get("identity")))

    print("answers that are refused are asked again")
    bad = {
        "boss_github_username": ["@octo", "two words", "-octo", "octo--person", "a" * 40, "  octo-person "],
        "project_name": ["a\tb", "ends with a tab\t", "good name"],
    }
    rc, out, topics, left = interview(lambda qid: bad.get(qid, [""]))
    identity = topics.get("identity", {})
    check("the interview ends with 0", rc == 0 and left == 0, "rc %s, %d left" % (rc, left))
    check("only the valid login is stored", identity.get("boss_github_username") == "octo-person",
          repr(identity.get("boss_github_username")))
    check("each invalid login was refused", out.count("That is not a GitHub login") == 5,
          str(out.count("That is not a GitHub login")))
    check("only the answer without a tab is stored", identity.get("project_name") == "good name",
          repr(identity.get("project_name")))
    check("each tabbed answer was refused", out.count("another control character") == 2,
          str(out.count("another control character")))

    print("the answers reach the config of a two-repository project")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, INSTALLED)
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder],
            lambda qid: ["octo-person" if qid == "boss_github_username" else ""], ASKED)
        after = json.loads(read(path))
        check("the flow ends with 0", rc == 0 and left == 0, "rc %s, %d left: %s" % (rc, left, out[-600:]))
        check("the login is in config.json", after.get("boss_github_username") == "octo-person",
              repr(after.get("boss_github_username")))
        check("every other key is as before", not lost(INSTALLED, after), ", ".join(lost(INSTALLED, after)))
        check("Enter does not raise a level that was set", after["dials"]["agent.spawn"]["level"] == 1,
              repr(after["dials"]["agent.spawn"]))
        check("and it is said on screen", "your answers are now in" in out, out[-600:])

    print("answers that cannot be applied stop the run, and one command is named")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, INSTALLED)
        with open(path, "w") as fh:
            fh.write("{broken")
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder],
            lambda qid: ["octo-person" if qid == "boss_github_username" else ""], ASKED)
        check("the flow does not end with 0", rc != 0, "rc %s: %s" % (rc, out[-600:]))
        check("config.json is byte for byte the same", read(path) == "{broken")
        check("it says the answers are only stored", "NOT yet in" in out, out[-600:])
        command = [line.strip() for line in out.splitlines() if "generate.py --answers" in line]
        check("and gives the command", len(command) == 1, repr(command))
        with open(path, "w") as fh:
            json.dump(INSTALLED, fh)
        done = subprocess.run(command[0] if command else "false", shell=True, capture_output=True, text=True)
        check("which works once the file is readable", done.returncode == 0, done.stderr)
        with open(path, "w") as fh:
            fh.write("{broken")
        done = subprocess.run(command[0] if command else "false", shell=True, capture_output=True, text=True)
        check("a file it cannot read stops it, and stays", done.returncode != 0 and read(path) == "{broken"
              and "cannot read" in done.stderr, done.stderr)

    print("Enter on every question loosens nothing that is already set")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, STRICT)
        rc, out, left = on_terminal(state, FLOW_RUN, [folder], lambda qid: [""], ASKED)
        after = json.loads(read(path))
        check("the flow ends with 0", rc == 0 and left == 0, "rc %s: %s" % (rc, out[-600:]))
        check("gates, levels, roles and name stay",
              after["gates"] == STRICT["gates"] and after["active_roles"] == ["executor"]
              and after["project"]["name"] == "kept-name"
              and [after["dials"][d]["level"] for d in ("agent.spawn", "merge.fast-path")] == [1, 1],
              json.dumps(after))
        check("a level at the built-in default is not recorded",
              "intent.generate" not in after["dials"], json.dumps(after["dials"]))
        check("what the spawn check uses is shown",
              "Dial levels the spawn check uses: agent.spawn 4" in out, out[-900:])

    print("a looser answer on purpose is kept back and named, with the command")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, STRICT)
        rc, out, left = on_terminal(state, FLOW_RUN, [folder], looser_answers, ASKED)
        after = json.loads(read(path))
        check("the values stay", after["gates"]["security_review"] is True
              and after["dials"]["agent.spawn"]["level"] == 1, json.dumps(after))
        check("both are named", "gates.security_review stays true" in out
              and "The level in use stays: agent.spawn 4 (you answered 5)" in out, out[-900:])
        commands = [line.strip() for line in out.splitlines() if "--allow-looser gates.security_review" in line]
        check("with one command each", len(commands) == 1, out[-900:])
        done = subprocess.run(commands[0] if commands else "false", shell=True, capture_output=True, text=True)
        after = json.loads(read(path))
        check("which changes that one value only", done.returncode == 0
              and after["gates"]["security_review"] is False and after["dials"]["agent.spawn"]["level"] == 1
              and after["gates"]["human_approval_before_merge"] is True, done.stderr + json.dumps(after))

    print("on a fresh install the answers apply")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, {"repo": "acme/plans"})
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder],
            lambda qid: ["octo-person"] if qid == "boss_github_username" else looser_answers(qid), ASKED)
        after = json.loads(read(path))
        check("the looser gate is written", rc == 0 and after["gates"]["security_review"] is False
              and "Kept as they were" not in out, json.dumps(after))
        check("a higher level is not, and that is said", "dials" not in after
              and "The level in use stays: agent.spawn 4 (you answered 5)" in out
              and "spawn check uses: agent.spawn 4" in out, out[-900:])

    print("Enter on every dial question changes no dial")
    for lowered in (None, 2):
        with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
            path = project(folder, {"repo": "acme/plans"})
            if lowered:
                registry(state, "from fx_engine.dial_registry import lower_dial_from_interview as low; "
                                "low('agent.spawn', %d)" % lowered)
            before = registry(state, "")
            rc, out, left = on_terminal(
                state, FLOW_RUN, [folder],
                lambda qid: ["octo-person" if qid == "boss_github_username" else ""], ASKED)
            check("the registry is as it was", rc == 0 and registry(state, "") == before,
                  "rc %s: %s" % (rc, registry(state, "")))
            check("config.json got no dials", "dials" not in json.loads(read(path)), read(path))
            check("the level in use was offered",
                  "[%d]: " % (lowered or 4) in out, out[-900:])

    print("stopping in the middle and coming back")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, INSTALLED)
        on_terminal(state, FLOW_RUN, [folder], lambda qid: [typed(qid)], ASKED[:8])
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder], lambda qid: [""], ASKED[len(TOPICS["identity"]):])
        sessions = [n for n in os.listdir(os.path.join(state, "coldstart")) if n.startswith("cs-")]
        check("it says it continues", "continuing the interview you stopped" in out, out[:600])
        check("the finished topic is not asked again", rc == 0 and left == 0
              and "What is the project's name?" not in out, "rc %s, %d left" % (rc, left))
        check("one session, with the earlier answers", len(sessions) == 1
              and stored(state, sessions[0]).get("identity", {}).get("project_name") == typed("project_name"),
              repr(sessions))
        check("and they reach the config", json.loads(read(path)).get("boss_github_username") == "octo-person")

    print("Ctrl-D after the second question stops; nothing goes into the config")
    with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
        path = project(folder, INSTALLED)
        before = read(path)
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder],
            lambda qid: ["\x04"] if qid == "repo_owner" else [typed(qid)], ASKED[:3])
        check("the flow ends with 0 and says stopped", rc == 0 and "stopped" in out,
              "rc %s: %s" % (rc, out[-500:]))
        check("config.json is byte for byte the same", read(path) == before)
        check("the real owner is offered, not a placeholder", "[acme]" in out and "[your-org]" not in out,
              out[-500:])
        rc, out, left = on_terminal(
            state, FLOW_RUN, [folder],
            lambda qid: ["octo-person" if qid == "boss_github_username" else ""], ASKED[2:])
        after = json.loads(read(path))
        check("going on asks only what is open", rc == 0 and left == 0
              and "What is the project's name?" not in out and "GitHub org/user" in out,
              "rc %s, %d left: %s" % (rc, left, out[:600]))
        sessions = [n for n in os.listdir(os.path.join(state, "coldstart")) if n.startswith("cs-")]
        identity = stored(state, sessions[0]).get("identity", {})
        check("the typed answers are still there", len(sessions) == 1
              and identity.get("project_name") == typed("project_name"), repr(identity))
        project_keys = after.get("project", {})
        check("no placeholder reaches the config", project_keys.get("repo_owner") == "acme"
              and not {"my-project", "your-org", "A software project.", "general software"}
              & set(project_keys.values()), repr(project_keys))

    print("letters outside ASCII are no GitHub login, in a UTF-8 locale too")
    have = subprocess.run(["locale", "-a"], capture_output=True, text=True).stdout.split()
    utf8 = next((n for n in have if n.lower().replace("-", "") == "en_us.utf8"), None)
    if utf8 is None:
        print("  SKIP: this machine has no en_US.utf8 locale")
    else:
        saved = {k: os.environ.get(k) for k in ("LANG", "LC_ALL")}
        os.environ.update(LANG=utf8, LC_ALL=utf8)
        wide = "\uff4f\uff43\uff54\uff4f"
        rc, out, topics, left = interview(
            lambda qid: ["j\u00fcrgen", "\u00e9", "stra\u00df", wide, "octo-person"]
            if qid == "boss_github_username" else [""])
        for k, v in saved.items():
            os.environ.pop(k) if v is None else os.environ.__setitem__(k, v)
        check("each one was refused", out.count("That is not a GitHub login") == 4,
              str(out.count("That is not a GitHub login")))
        check("the ASCII login is stored",
              topics.get("identity", {}).get("boss_github_username") == "octo-person",
              repr(topics.get("identity", {}).get("boss_github_username")))

    print("FAILED: %d" % len(FAILED) if FAILED else "all passed")
    return 1 if FAILED else 0


def test_the_interview_on_a_real_terminal():
    assert main() == 0, FAILED


if __name__ == "__main__":
    sys.exit(main())
