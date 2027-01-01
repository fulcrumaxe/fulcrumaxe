"""A project with a secret scan gets a green first pull request from an install.

Installs the engine into an empty project, in both layouts, commits what was
installed and runs gitleaks with its default rules over that commit: no hits.
Where gitleaks is not installed the test is skipped; CI sets
FX_REQUIRE_GITLEAKS=1, and there a missing gitleaks fails instead.
"""

import json
import os
import shutil
import subprocess

import pytest

SRC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GITLEAKS = os.environ.get("GITLEAKS_BIN") or shutil.which("gitleaks")


def _run(args, env, **kw):
    done = subprocess.run(args, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, **kw)
    return done.returncode, done.stdout + done.stderr


def _install(tmp_path, layout):
    """An install into a new empty project, with no real gh or claude in reach."""
    stand_ins = tmp_path / "bin"
    home = tmp_path / "home"
    project = tmp_path / "project"
    for folder in (stand_ins, home, project):
        folder.mkdir()
    for name in ("gh", "claude"):
        (stand_ins / name).write_text("#!/bin/sh\nexit 1\n")
        (stand_ins / name).chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "GH_", "GITHUB_", "GIT_", "AUTONOMOUS_"))}
    env.update(HOME=str(home), PATH=f"{stand_ins}{os.pathsep}{env['PATH']}", CLAUDE_BIN=str(stand_ins / "claude"),
               GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1")
    git = ["git", "-C", str(project), "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
    assert _run(["git", "init", "-q", str(project)], env)[0] == 0
    bootstrap = ["bash", os.path.join(SRC, "loop-bootstrap", "bootstrap.sh"), "--repo", "acme/plans",
                 "--layout", layout, str(project)]
    code, out = _run(bootstrap, env, timeout=600)
    assert code == 0, out[-3000:]
    return project, env, git, bootstrap


def test_an_older_record_is_read_and_converted_by_the_next_update(tmp_path):
    project, env, git, bootstrap = _install(tmp_path, "1")
    path = project / ".autonomous-team" / "engine-files.json"
    record = json.loads(path.read_text())
    new_form = {row["path"]: row["sha256"] for row in record["created"]}
    assert new_form, "the install recorded nothing as created"
    record["created"] = new_form  # as engines up to now wrote it
    path.write_text(json.dumps(record, indent=1) + "\n")

    # The commit step reads the older form: every recorded file is staged.
    added = os.path.join(SRC, "scripts", "lib", "add_installed.py")
    code, out = _run(["python3", added, "--root", str(project)], env)
    assert code == 0, out
    staged = set(_run(git + ["diff", "--cached", "--name-only"], env)[1].split())
    assert set(new_form) <= staged

    code, out = _run(bootstrap, env, timeout=600)
    assert code == 0, out[-3000:]
    assert {row["path"]: row["sha256"] for row in json.loads(path.read_text())["created"]} == new_form


@pytest.mark.parametrize("layout", ["1", "2"])
def test_installed_files_pass_a_default_secret_scan(tmp_path, layout):
    if not GITLEAKS:
        message = "gitleaks is not installed: the installed files were NOT scanned for secrets"
        if os.environ.get("FX_REQUIRE_GITLEAKS") == "1":
            pytest.fail(message)
        pytest.skip(message)
    project, env, git, _ = _install(tmp_path, layout)
    for step in (["add", "-A"], ["commit", "-qm", "install"]):
        code, out = _run(git + step, env)
        assert code == 0, out
    assert (project / ".autonomous-team" / "engine-files.json").is_file()

    report = tmp_path / "gitleaks.json"
    code, out = _run([GITLEAKS, "git", str(project), "--no-banner", "--redact=100", "-f", "json", "-r", str(report)],
                     env, timeout=600)
    found = json.loads(report.read_text()) if report.is_file() else None
    assert found is not None, out[-3000:]
    assert [f"{x['File']}:{x['StartLine']} {x['RuleID']}" for x in found] == []
    assert code == 0, out[-3000:]

    # Some scans read only the added lines, with no file names: no rule or allow list that goes by a path applies there.
    shown = subprocess.run(git + ["show", "--format=", "--text", "--no-textconv", "-U0", "HEAD"], env=env, capture_output=True, check=True)
    added, header = [], False
    for line in shown.stdout.split(b"\n"):
        if line.startswith((b"diff --git ", b"@@")):
            header = line.startswith(b"d")
        elif not header and line.startswith(b"+"):
            added.append(line[1:])
    assert added
    done = subprocess.run([GITLEAKS, "stdin", "--no-banner", "--redact=100"], env=env, input=b"\n".join(added) + b"\n",
                          capture_output=True, timeout=600)
    assert done.returncode == 0, done.stderr.decode(errors="replace")[-3000:]
