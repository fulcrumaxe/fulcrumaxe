#!/usr/bin/env python3
"""The browser server for looks at a project's screens: asked, added, warned about, removed.

The helper is run as a program on throwaway projects, then a real install is made
and undone. No network: gh and claude are stubs that fail.
"""

import json
import os
import pty
import select
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

SRC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER = os.path.join(SRC, "scripts", "lib", "browser_check.py")
NAME = "chrome-devtools"
ARGS = ["-y", "chrome-devtools-mcp@1.17.0", "--headless", "--isolated",
        "--no-usage-statistics", "--no-performance-crux"]


def helper(*args):
    return subprocess.run([sys.executable, "-I", HELPER, *args], capture_output=True, text=True,
                          stdin=subprocess.DEVNULL)


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def put(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle)


class Helper(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.project = work.name
        self.mcp = os.path.join(self.project, ".mcp.json")
        self.config = os.path.join(self.project, ".autonomous-team", "config.json")
        put(self.config, {"repo": "acme/widget"})

    def test_without_a_terminal_nothing_is_asked_and_the_way_on_is_said(self):
        done = helper("offer", self.project)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("browser_check.py on ", done.stdout)
        self.assertFalse(os.path.exists(self.mcp))
        self.assertEqual(load(self.config), {"repo": "acme/widget"})

    def test_on_adds_a_pinned_server_and_keeps_the_rest(self):
        put(self.mcp, {"mcpServers": {"mine": {"command": "x"}}})
        self.assertEqual(helper("on", self.project).returncode, 0)
        servers = load(self.mcp)["mcpServers"]
        self.assertEqual(servers["mine"], {"command": "x"})
        self.assertEqual(servers[NAME]["command"], "npx")
        self.assertEqual(servers[NAME]["args"][:6], ARGS)
        self.assertEqual(load(self.config)["repo"], "acme/widget")

    def test_an_entry_of_the_same_name_is_never_changed_or_removed(self):
        own = {"mcpServers": {NAME: {"command": "my-own"}}}
        put(self.mcp, own)
        self.assertEqual(helper("on", self.project).returncode, 0)
        self.assertEqual(load(self.mcp), own)
        self.assertEqual(helper("remove", self.project).returncode, 0)
        self.assertEqual(load(self.mcp), own)

    def test_a_broken_file_is_left_alone(self):
        with open(self.mcp, "w", encoding="utf-8") as handle:
            handle.write("{not json")
        self.assertEqual(helper("on", self.project).returncode, 1)
        with open(self.mcp, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "{not json")

    def test_a_yes_without_the_server_warns_with_a_command_that_parses(self):
        self.assertEqual(helper("missing", self.project).returncode, 0)
        helper("on", self.project)
        self.assertEqual(helper("missing", self.project).returncode, 0)
        os.unlink(self.mcp)
        done = helper("missing", self.project)
        self.assertEqual(done.returncode, 3)
        self.assertIn("[WARN]", done.stdout)
        # Options before the name, then "--", then the server's own command line.
        self.assertIn(f"claude mcp add -s project {NAME} -- npx {' '.join(ARGS)}", done.stdout)

    def test_remove_takes_only_what_was_put_in(self):
        helper("on", self.project)
        preview = helper("remove", self.project, "--dry-run")
        self.assertIn("would take", preview.stdout)
        self.assertTrue(os.path.exists(self.mcp))
        helper("remove", self.project)
        self.assertFalse(os.path.exists(self.mcp))

    def test_remove_keeps_a_file_that_was_there_and_an_entry_that_was_edited(self):
        put(self.mcp, {"mcpServers": {}})
        helper("on", self.project)
        helper("remove", self.project)
        self.assertEqual(load(self.mcp), {"mcpServers": {}})
        helper("on", self.project)
        edited = load(self.mcp)
        edited["mcpServers"][NAME]["args"].append("--viewport=800x600")
        put(self.mcp, edited)
        self.assertIn("kept", helper("remove", self.project).stdout)
        self.assertEqual(load(self.mcp), edited)

    def test_an_entry_of_ours_from_before_the_flags_is_still_removed(self):
        old = {"command": "npx", "args": ARGS[:4]}
        put(self.mcp, {"mcpServers": {NAME: old}})
        put(self.config, {"browser_check": {"enabled": True, "added": old, "created_file": True}})
        self.assertIn("taking", helper("remove", self.project).stdout)
        self.assertFalse(os.path.exists(self.mcp))

    def test_the_file_keeps_its_indentation(self):
        with open(self.mcp, "w", encoding="utf-8") as handle:
            handle.write('{\n\t"mcpServers": {\n\t\t"mine": {"command": "x"}\n\t}\n}\n')
        self.assertEqual(helper("on", self.project).returncode, 0)
        with open(self.mcp, encoding="utf-8") as handle:
            self.assertIn('\n\t"mcpServers"', handle.read())

    def test_a_chrome_path_is_written_only_when_needed_and_said(self):
        sys.path.insert(0, os.path.dirname(HELPER))
        self.addCleanup(sys.path.remove, os.path.dirname(HELPER))
        import browser_check

        usual = browser_check.USUAL_CHROME[0]
        with mock.patch.object(browser_check.os.path, "exists", lambda path: path == usual):
            self.assertEqual(browser_check.chrome_args(), ([], ""))
        with mock.patch.object(browser_check.os.path, "exists", lambda path: False), \
                mock.patch.object(browser_check.shutil, "which", lambda name: "/elsewhere/" + name):
            args, note = browser_check.chrome_args()
        self.assertEqual(args, ["--executablePath", "/elsewhere/google-chrome"])
        self.assertIn("committed", note)


class Card(unittest.TestCase):
    """The start line is a command: every role text reads it from main, not from a PR."""

    def test_the_start_line_is_read_from_main(self):
        for path in ("agents/browser-tester.md", ".claude/agents/browser-tester.md",
                     "fx_engine/spawn_templates/browser-tester.tmpl"):
            with open(os.path.join(SRC, path), encoding="utf-8") as handle:
                text = handle.read()
                self.assertIn("git show refs/fulcrumaxe/main-head:.autonomous-team/config.json", text, path)
                self.assertNotIn("FETCH_HEAD", text, path)  # one per directory, any fetch moves it
            if path.endswith(".md"):
                # The PR ref outlives a run: a failed fetch must not serve the old head.
                self.assertIn('git rev-parse --verify "refs/fulcrumaxe/pr/{pr_number}^{commit}") &&', text, path)
                self.assertIn('git archive "$sha"', text, path)
                self.assertIn("--json headRefOid", text, path)


class Install(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.work = os.path.realpath(work.name)
        for folder in ("bin", "tmp", "home"):
            os.mkdir(os.path.join(self.work, folder))
        for name in ("gh", "claude"):
            stub = os.path.join(self.work, "bin", name)
            with open(stub, "w", encoding="utf-8") as handle:
                handle.write("#!/bin/sh\nexit 97\n")
            os.chmod(stub, 0o755)
        drop = ("LOOP_BOOTSTRAP_LAYOUT", "FX_LAYOUT", "FX_PROJECT_ROOT", "FX_ENGINE_DIR", "REPO_ROOT",
                "AUTONOMOUS_TEAM_STATE_DIR", "AUTONOMOUS_TEAM_REPO", "AUTONOMOUS_TEAM_REPO_ROOT",
                "COLDSTART_AGENT_DRIVEN", "COLDSTART_HALT_NONINTERACTIVE")
        self.env = {k: v for k, v in os.environ.items() if k not in drop}
        self.env.update(PATH=os.path.join(self.work, "bin") + os.pathsep + os.environ["PATH"],
                        HOME=os.path.join(self.work, "home"), TMPDIR=os.path.join(self.work, "tmp"),
                        CLAUDE_BIN=os.path.join(self.work, "bin", "claude"),
                        FX_SKIP_MEMORY_SEED="1", BOOTSTRAP_SKIP_TEAMLOG="1")
        self.project = os.path.join(self.work, "project")
        subprocess.run(["git", "init", "-q", "-b", "main", self.project], check=True, env=self.env)
        self.command = ["bash", os.path.join(SRC, "loop-bootstrap", "bootstrap.sh"),
                        "--repo", "acme/widget", "--layout", "2", self.project]
        self.mcp = os.path.join(self.project, ".mcp.json")

    def quiet_install(self):
        done = subprocess.run(self.command, env=self.env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=600)
        self.assertEqual(done.returncode, 0, done.stdout[-3000:] + done.stderr[-3000:])
        return done.stdout

    def terminal_install(self, answer):
        """Run the installer on a terminal and answer the question when it comes."""
        # not pty.fork() + exec: a test guard may refuse exec, and the fork would live on
        terminal, side = pty.openpty()
        install = subprocess.Popen(self.command, env=self.env, stdin=side, stdout=side, stderr=side,
                                   start_new_session=True)
        os.close(side)
        seen, answered, until = b"", False, time.monotonic() + 600
        while time.monotonic() < until:
            if not select.select([terminal], [], [], 1)[0]:
                continue
            try:
                chunk = os.read(terminal, 4096)
            except OSError:
                break
            if not chunk:
                break
            seen += chunk
            if not answered and b"screens to check in a browser? [y/N]" in seen:
                os.write(terminal, answer.encode() + b"\n")
                answered = True
        if time.monotonic() >= until:
            install.kill()
        status = install.wait(timeout=60)
        os.close(terminal)
        text = seen.decode(errors="replace")
        self.assertEqual(status, 0, text[-3000:])
        return text

    def test_no_terminal_says_how_with_the_project_path(self):
        out = self.quiet_install()
        script = os.path.join(self.project, ".fulcrumaxe/engine/scripts/lib/browser_check.py")
        self.assertIn(f"python3 -I {script} on {self.project}", out)
        self.assertFalse(os.path.exists(self.mcp))

    def test_yes_adds_it_asks_once_and_uninstall_takes_it_away(self):
        self.assertIn("screens to check", self.terminal_install("y"))
        self.assertEqual(load(self.mcp)["mcpServers"][NAME]["args"][:6], ARGS)
        record = load(os.path.join(self.project, ".autonomous-team/engine-files.json"))
        self.assertIn(".mcp.json", [row["path"] for row in record["created"]])
        self.assertNotIn("screens to check", self.terminal_install("n"))
        uninstall = ["bash", os.path.join(SRC, "scripts", "uninstall-engine.sh"),
                     "--engine-root", SRC, "--repo-root", self.project]
        preview = subprocess.run(uninstall, env=self.env, capture_output=True, text=True, timeout=300)
        self.assertEqual(preview.returncode, 10, preview.stdout + preview.stderr)
        self.assertIn("would take the chrome-devtools server", preview.stdout)
        self.assertTrue(os.path.exists(self.mcp))
        done = subprocess.run(uninstall + ["--apply"], env=self.env, capture_output=True, text=True,
                              timeout=300)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(os.path.exists(self.mcp))


if __name__ == "__main__":
    unittest.main(verbosity=2)
