#!/usr/bin/env python3
"""The coldstart interview, typed through a real pseudo terminal.

Every question must reach the person, and answers.json must hold exactly what
was typed (or the manifest default when Enter is pressed). Run directly:
python3 tests/test_coldstart_interview_tty.py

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
        os.write(master, pending.pop(0).encode() + b"\r")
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


print("every question answered with its own value")
rc, out, topics, left = interview(lambda qid: [typed(qid)])
check("the interview ends with 0", rc == 0, "rc %s: %s" % (rc, out[-400:]))
check("every question was asked", left == 0, "%d never asked" % left)
compare("answers.json holds what was typed", topics, lambda q: typed(q["id"]))

print("Enter on every question")
rc, out, topics, left = interview(lambda qid: [""])
check("the interview ends with 0", rc == 0, "rc %s: %s" % (rc, out[-400:]))
check("every question was asked", left == 0, "%d never asked" % left)
compare("answers.json holds the defaults", topics, lambda q: str(q.get("default", "")))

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
    check("a ceiling someone set still binds", after["dials"]["agent.spawn"]["level"] == 2,
          repr(after["dials"]["agent.spawn"]))
    check("and it is said on screen", "your answers are now in" in out, out[-600:])

print("without a login nothing is written, and one command is named")
with tempfile.TemporaryDirectory() as state, tempfile.TemporaryDirectory() as folder:
    path = project(folder, INSTALLED)
    before = read(path)
    rc, out, left = on_terminal(state, FLOW_RUN, [folder], lambda qid: [""], ASKED)
    check("the flow ends with 0", rc == 0, "rc %s: %s" % (rc, out[-600:]))
    check("config.json is byte for byte the same", read(path) == before)
    check("it says the answers are only stored", "NOT yet in" in out, out[-600:])
    command = [line.strip() for line in out.splitlines() if "generate.py --answers" in line]
    check("and gives the command", len(command) == 1, repr(command))
    with open(path, "w") as fh:
        json.dump(dict(INSTALLED, boss_github_username="octo-person"), fh)
    done = subprocess.run(command[0] if command else "false", shell=True, capture_output=True, text=True)
    check("which works once the login is in the file", done.returncode == 0, done.stderr)
    with open(path, "w") as fh:
        fh.write("{broken")
    done = subprocess.run(command[0] if command else "false", shell=True, capture_output=True, text=True)
    check("a file it cannot read stops it, and stays", done.returncode != 0 and read(path) == "{broken"
          and "cannot read" in done.stderr, done.stderr)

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

print("FAILED: %d" % len(FAILED) if FAILED else "all passed")
sys.exit(1 if FAILED else 0)
