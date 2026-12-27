#!/usr/bin/env python3
"""A panel comment reaches the Discussion in a fresh two-repository install.

The project is installed by coldstart-unified.sh, as a person's would be. The
finishing step is then replayed the way Claude Code runs it: every SubagentStop
command in the installed settings.json, with a payload and a transcript of the
recorded shape. gh is a stand-in that notes what it was asked; no claude.

Also here: every hook this repository registers for itself is either in the
installed settings or has a written reason below, and the roles that leave a
comment run in their own worktree.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

SRC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# (event, script) of this repository's settings that an install does not get, and why.
NOT_INSTALLED = {
    ("SubagentStop", "subagent_stop_dial_audit.py"):
        "a protected file; whether installs get it is the owner's decision",
    ("SubagentStop", "fleet_unregister.py"):
        "removes only the display rows fleet_register.py adds",
    ("PreToolUse", "fleet_register.py"):
        "display rows for the dashboard; they never count against the cap",
    ("PreToolUse", "engine-agent-start.sh"):
        "reports to the cloud bridge, which an install does not set up",
    ("PostToolUse", "engine-agent-linked.sh"):
        "reports to the cloud bridge, which an install does not set up",
}

COMMENT_ROLES = ("technical-architect", "product-owner", "cost-analyst", "performance-expert",
                 "security-expert", "researcher", "ux-designer", "project-manager")

GH = '''#!{python}
import json, os, sys
args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a") as log:
    log.write(json.dumps(args) + "\\n")
text = " ".join(args)
if args[:2] == ["auth", "status"]:
    sys.exit(0)
if args[:2] == ["api", "repos/acme/plans"] or args[:2] == ["api", "repos/acme/code"]:
    print("true" if ".permissions.push" in args else args[1][len("repos/"):])
    sys.exit(0)
if args[:2] == ["api", "graphql"]:
    if "addDiscussionComment" in text:
        print(json.dumps({{"data": {{"addDiscussionComment": {{"comment": {{"id": "C1"}}}}}}}}))
    elif "comments(first" in text:
        page = {{"hasNextPage": False, "endCursor": None}}
        print(json.dumps({{"data": {{"repository": {{"discussion": {{"comments": {{"nodes": [], "pageInfo": page}}}}}}}}}}))
    else:
        found = {{"id": "D1", "title": "[Feature] x", "body": "<!-- STATUS:DISCUSSING SINCE:x -->"}}
        print(json.dumps({{"data": {{"repository": {{"discussion": found}}}}}}))
    sys.exit(0)
sys.exit(1)
'''


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def put(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def hooks_of(settings):
    """{(event, matcher, script name): command}"""
    found = {}
    for event, entries in settings.get("hooks", {}).items():
        for entry in entries:
            matcher = entry.get("matcher", "")
            # "" and ".*" both mean every agent; the install writes the second.
            if event == "SubagentStop" and matcher == ".*":
                matcher = ""
            for hook in entry.get("hooks", []):
                script = re.findall(r"[\w-]+\.(?:sh|py)\b", hook["command"])[-1]
                found[(event, matcher, script)] = hook["command"]
    return found


class Fresh(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        cls.work = os.path.realpath(work.name)
        cls.project = os.path.join(cls.work, "repo")
        cls.log = os.path.join(cls.work, "gh.log")
        put(os.path.join(cls.work, "bin", "gh"), GH.format(python=sys.executable))
        put(os.path.join(cls.work, "bin", "claude"), "#!/bin/sh\nexit 97\n")
        for name in ("gh", "claude"):
            os.chmod(os.path.join(cls.work, "bin", name), 0o755)
        engine = os.path.join(cls.work, "eng")
        for name in (".claude", "scripts", "loop-bootstrap", "fx_engine", "hooks", "agents", "commands",
                     "open-source", "engine", "schemas", "templates"):
            if os.path.isdir(os.path.join(SRC, name)):
                shutil.copytree(os.path.join(SRC, name), os.path.join(engine, name), symlinks=True)
        shutil.copy(os.path.join(SRC, "requirements.txt"), engine)
        python = os.path.join(engine, ".venv", "bin", "python3")
        put(python, "#!/bin/sh\nexit 0\n")
        os.chmod(python, 0o755)
        code = os.path.join(cls.work, "code.git")
        put(os.path.join(cls.work, "home", ".gitconfig"),
            f'[url "{code}"]\n\tinsteadOf = https://github.com/acme/code.git\n'
            "[user]\n\tname = t\n\temail = t@example.invalid\n")
        drop = ("LOOP_BOOTSTRAP_LAYOUT", "AUTONOMOUS_TEAM_STATE_DIR", "AUTONOMOUS_TEAM_REPO", "FX_LAYOUT",
                "FX_PROJECT_ROOT", "FX_ENGINE_DIR", "REPO_ROOT", "AUTONOMOUS_TEAM_REPO_ROOT",
                "CLAUDE_PROJECT_DIR",
                # set by pytest and by tests/conftest.py; the hooks must see a session's environment
                "PYTEST_CURRENT_TEST", "SANDBOX_MAIN_REPO_ROOT")
        cls.env = {k: v for k, v in os.environ.items() if k not in drop}
        cls.env.update(HOME=os.path.join(cls.work, "home"), GH_LOG=cls.log, BOOTSTRAP_SKIP_TEAMLOG="1",
                       COLDSTART_STATE_ROOT=os.path.join(cls.work, "root"), GIT_ALLOW_PROTOCOL="file",
                       PATH=os.path.join(cls.work, "bin") + os.pathsep + os.environ["PATH"],
                       CLAUDE_BIN=os.path.join(cls.work, "bin", "claude"))
        cls.git("init", "-q", "-b", "main", cls.project, cwd=cls.work)
        cls.git("commit", "-q", "--allow-empty", "-m", "init")
        cls.git("init", "-q", "--bare", code, cwd=cls.work)
        cls.git("push", "-q", code, "HEAD:refs/heads/main")
        cls.git("remote", "add", "origin", "https://github.com/acme/plans.git")
        done = subprocess.run(
            ["bash", os.path.join(engine, "scripts", "coldstart-unified.sh"), "--repo", "acme/plans",
             "--path", cls.project, "--name", "widget", "--mode", "existing",
             "--code-repo", "acme/code", "--code-default-branch", "main"],
            env=cls.env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=600)
        cls.installed = os.path.join(cls.project, ".fulcrumaxe", "engine")
        if not os.path.isdir(cls.installed):
            raise AssertionError("no install:\n" + done.stdout[-3000:] + done.stderr[-3000:])
        cls.git("add", "-A")
        cls.git("commit", "-q", "-m", "install")

    @classmethod
    def git(cls, *args, cwd=None):
        subprocess.run(["git", *args], cwd=cwd or cls.project, env=cls.env, check=True,
                       capture_output=True)

    def settings(self):
        return load(os.path.join(self.project, ".claude", "settings.json"))

    def test_every_hook_of_ours_is_installed_or_says_why_not(self):
        ours = set(hooks_of(load(os.path.join(SRC, ".claude", "settings.json"))))
        theirs = set(hooks_of(self.settings()))
        missing = {key for key in ours - theirs if (key[0], key[2]) not in NOT_INSTALLED}
        self.assertEqual(missing, set(), "install these, or give a reason in NOT_INSTALLED; the install wrote "
                         + json.dumps(self.settings().get("hooks")))
        stale = set(NOT_INSTALLED) - {(event, script) for event, _, script in ours - theirs}
        self.assertEqual(stale, set(), "these reasons are no longer needed")

    def test_comment_roles_run_in_their_own_worktree(self):
        for role in COMMENT_ROLES:
            path = os.path.join(self.project, ".claude", "agents", f"fx-{role}.md")
            with open(path, encoding="utf-8") as handle:
                front = handle.read().split("---")[1]
            self.assertIn("\nisolation: worktree\n", front, role)

    def finish(self, role, number, leading, filename="comment.md", text=None, prefix="fx-"):
        """Record a spawn, leave a file in its worktree, run what runs when it stops; return gh's calls."""
        event = f"{role}-{number}-1766600000"
        tree = os.path.join(self.project, ".claude", "worktrees", f"agent-{number}")
        self.git("worktree", "add", "-q", "--detach", tree, cwd=self.project)
        subprocess.run([sys.executable, "-m", "fx_engine.spawn_registry", "record", event, role, str(number)],
                       cwd=self.project, env=dict(self.env, PYTHONPATH=self.installed), check=True)
        text = text or f"the panel's view on {number}"
        put(os.path.join(tree, ".discussion-outbox", filename), text)
        records = [{"type": "attachment", "isSidechain": True, "attachment": {"type": "queued_command"}}
                   ] * leading
        records.append({"type": "user", "isSidechain": True, "message": {
            "role": "user", "content": f"Look at Discussion #{number}.\n\nhook_event_id={event}\n"}})
        transcript = os.path.join(self.work, f"agent-{number}.jsonl")
        put(transcript, "".join(json.dumps(r) + "\n" for r in records))
        payload = {"session_id": "s1", "transcript_path": os.path.join(self.work, "session.jsonl"),
                   "cwd": tree, "hook_event_name": "SubagentStop", "stop_hook_active": False,
                   "agent_id": f"a{number}", "agent_type": prefix + role,
                   "agent_transcript_path": transcript, "last_assistant_message": "done"}
        open(self.log, "w").close()
        errors = []
        for (name, _, _), command in hooks_of(self.settings()).items():
            if name == "SubagentStop":
                done = subprocess.run(["bash", "-c", command], input=json.dumps(payload), text=True,
                                      cwd=self.project, capture_output=True, timeout=300,
                                      env=dict(self.env, CLAUDE_PROJECT_DIR=self.project))
                errors.append(done.stderr[-2000:])
        with open(self.log, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle], "".join(errors)

    def assert_posted_once(self, role, number, leading):
        calls, errors = self.finish(role, number, leading)
        posted = [args for args in calls if "addDiscussionComment" in " ".join(args)]
        self.assertEqual(len(posted), 1, errors)
        self.assertIn(f"body=the panel's view on {number}", posted[0])

    def test_a_panelist_comment_is_posted(self):
        self.assert_posted_once("technical-architect", 4, leading=0)

    def test_and_when_the_transcript_starts_with_attachments(self):
        self.assert_posted_once("product-owner", 5, leading=3)

    def assert_spec_held(self, number):
        spec = "<!-- STATUS:SPEC_READY SINCE:2026-01-01T00:00:00Z -->\n\n## Spec (Acceptance)\n"
        calls, errors = self.finish("project-manager", number, leading=0, filename="body.md", text=spec)
        self.assertTrue(any("discussion(number" in " ".join(args) for args in calls), errors)
        self.assertFalse(any("updateDiscussion" in " ".join(args) for args in calls), errors)
        self.assertIn(f"body for D#{number} NOT posted", errors)

    def test_a_spec_is_never_marked_ready_without_the_persons_yes(self):
        self.assert_spec_held(6)
        self.install(2)  # and the same after an update
        self.assert_spec_held(7)

    def test_the_plugins_role_names_are_accepted(self):
        calls, errors = self.finish("security-expert", 10, leading=0, prefix="fulcrumaxe:")
        self.assertTrue(any("addDiscussionComment" in " ".join(args) for args in calls), errors)

    def test_an_installer_dry_run_knows_the_hooks_are_there(self):
        done = self.install(2, "--dry-run")
        self.assertIn("engine hooks already registered", done)

    def test_nor_in_a_layout_1_install_fresh_or_updated(self):
        project = os.path.join(self.work, "one")
        self.git("init", "-q", "-b", "main", project, cwd=self.work)
        self.git("commit", "-q", "--allow-empty", "-m", "init", cwd=project)
        old = self.project, self.installed
        self.project = self.installed = project
        try:
            for number in (8, 9):  # fresh, then updated
                self.install(1)
                self.assert_spec_held(number)
        finally:
            self.project, self.installed = old

    def install(self, layout, *more):
        """Run the installer on the project, again if it is installed, and commit what it wrote."""
        done = subprocess.run(
            ["bash", os.path.join(SRC, "loop-bootstrap", "bootstrap.sh"), "--repo", "acme/plans",
             "--layout", str(layout), *more, self.project],
            env=self.env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=600)
        self.assertEqual(done.returncode, 0, done.stdout[-3000:] + done.stderr[-3000:])
        if not more:
            self.git("add", "-A", cwd=self.project)
            self.git("commit", "-q", "--allow-empty", "-m", "installed", cwd=self.project)
        return done.stdout


class Rewrites(unittest.TestCase):
    """Which Discussions an agent's body.md may replace, outside the engine's own repositories."""

    def post(self, current, later=None, repo="acme/plans"):
        sys.path.insert(0, SRC)
        self.addCleanup(sys.path.remove, SRC)
        from fx_engine import discussion_outbox as outbox

        class GitHub(outbox.GitHubClient):
            reads, written = 0, []

            def get_discussion(self, repo, number):
                self.reads += 1
                return {"id": "D1", "title": "x", "body": current if self.reads == 1 or later is None else later}

            def update_body(self, repo, number, text):
                self.written = [text]
                return {}

        github = GitHub()
        new = "<!-- STATUS:DISCUSSING SINCE:y -->\n\nnew text\n"
        row = outbox._process_body(new, "project-manager", 1, github, repo, "s", "a", repo_root=SRC)
        return row["outcome"], github.written

    def test_open_ones_are_written(self):
        for current in ("a person's own words, no marker", "<!-- STATUS:DISCUSSING SINCE:x -->\n",
                        "<!-- STATUS:CONSENSUS SINCE:x -->\n"):
            outcome, written = self.post(current)
            self.assertEqual((outcome, len(written)), ("posted", 1), current)

    def test_every_other_state_is_left_alone(self):
        marker = "<!-- STATUS:%s SINCE:x -->\n\nagreed\n"
        states = [marker % word for word in ("SPEC_READY", "IMPLEMENTING", "REVIEWING", "DONE", "PARKED",
                                             "CLOSED", "SOMETHING_NEW")]
        damaged = ["<!-- STATUS:DISCUSSING SINCE:x\n", "<!-- STATUS: DONE -->\n", "<!-- status:done -->\n",
                   "# title\n<!-- STATUS:DONE SINCE:x -->\n", "STATUS: DONE\n",
                   "<!-- STATUS:DISCUSSING SINCE:<!--STATUS:DONE -->\n"]
        for current in states + damaged:
            outcome, written = self.post(current)
            self.assertTrue(outcome.startswith("refused:") and not written, (current, outcome))

    def test_one_that_moved_on_before_the_write_is_left_alone(self):
        outcome, written = self.post("<!-- STATUS:DISCUSSING SINCE:x -->\n",
                                     later="<!-- STATUS:IMPLEMENTING SINCE:x -->\n")
        self.assertEqual((outcome, written), ("refused:past_consensus", []))


if __name__ == "__main__":
    unittest.main(verbosity=2)
