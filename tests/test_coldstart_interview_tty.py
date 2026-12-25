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


def interview(lines_for):
    """Run the interview on a pty; lines_for(question_id) gives what is typed."""
    with tempfile.TemporaryDirectory() as state:
        env = dict(os.environ, AUTONOMOUS_TEAM_STATE_DIR=state, TERM="dumb")
        for name in ("COLDSTART_AGENT_DRIVEN", "COLDSTART_HALT_NONINTERACTIVE"):
            env.pop(name, None)
        script = 'source "$0"; _coldstart_halt_interview proj tty-test new /tmp/none'
        master, slave = pty.openpty()
        proc = subprocess.Popen(["bash", "-c", script, FLOW], stdin=slave,
                                stdout=slave, stderr=slave, env=env,
                                start_new_session=True)
        os.close(slave)
        out, seen, pending, todo = b"", 0, [], list(ASKED)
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
                    break
                pending = list(lines_for(todo.pop(0)[1]["id"]))
            os.write(master, pending.pop(0).encode() + b"\r")
        if proc.poll() is None:
            try:
                proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        os.close(master)
        path = os.path.join(state, "coldstart", "tty-test", "answers.json")
        topics = {}
        if os.path.exists(path):
            with open(path) as fh:
                topics = json.load(fh).get("topics", {})
        return proc.returncode, out.decode(errors="replace"), topics, len(todo)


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
    check("the ASCII login is stored", topics.get("identity", {}).get("boss_github_username") == "octo-person",
          repr(topics.get("identity", {}).get("boss_github_username")))

print("FAILED: %d" % len(FAILED) if FAILED else "all passed")
sys.exit(1 if FAILED else 0)
