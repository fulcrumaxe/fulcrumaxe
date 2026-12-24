"""A new Discussion is written by an agent and published by the Team Lead.

scripts/publish-discussions.py runs against a gh stand-in in a throwaway project; the
last tests read the agent cards and instructions as text.
"""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parent.parent
SCRIPT = ENGINE / "scripts" / "publish-discussions.py"
TITLE = 'Say "hello" to $(whoami) `now` @file; it\'s 100% -f'
BODY = '<!-- STATUS:SPEC_READY SINCE:2026-01-01T00:00:00Z -->\n\n@/etc/hostname $HOME `id` "quoted"\n'

GH = """#!{python}
import json, os, sys
with open(os.environ["GH_LOG"], "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
if any(a.startswith("query=mutation") for a in sys.argv):
    print(json.dumps({{"data": {{"createDiscussion": {{"discussion": {{"number": 12, "url": "u/12"}}}}}}}}))
else:
    print(json.dumps({{"data": {{"repository": {{"id": "R_1",
        "discussionCategories": {{"nodes": [{{"id": "C_1", "name": "General"}}]}},
        "discussions": {{"nodes": [{{"number": 3, "title": "taken", "url": "u/3"}}]}}}}}}}}))
"""


def git(*args, cwd):
    subprocess.run(["git", "-c", "user.name=ci", "-c", "user.email=ci@example.invalid", *args],
                   cwd=cwd, check=True, capture_output=True)


@pytest.fixture
def world(tmp_path):
    project = tmp_path / "project"
    (project / ".autonomous-team").mkdir(parents=True)
    git("init", "-q", cwd=project)
    git("commit", "-q", "--allow-empty", "-m", "one", cwd=project)
    write_config(project, {"repo": "acme/plans", "discussion_repo": "acme/plans", "code_repo": "acme/code"})
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "gh").write_text(GH.format(python=sys.executable))
    for name in ("claude", "tmux", "systemctl", "crontab"):
        (bin_dir / name).write_text("#!/bin/sh\nexit 97\n")
    for stub in bin_dir.iterdir():
        stub.chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("FX_", "AUTONOMOUS_", "GH_"))}
    env.update(PATH=f"{bin_dir}{os.pathsep}{env['PATH']}", CLAUDE_BIN="/bin/false", HOME=str(tmp_path),
               GH_LOG=str(tmp_path / "gh.log"), AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"),
               AUTONOMOUS_TEAM_REPO="acme/from-environment")
    return project, env, tmp_path / "gh.log"


def write_config(project, data):
    (project / ".autonomous-team" / "config.json").write_text(json.dumps(data))


def new_folder(checkout, title=TITLE, body=BODY, category="general", name="idea"):
    folder = checkout / ".discussion-outbox" / "new" / name
    folder.mkdir(parents=True)
    (folder / "title").write_text(title + "\n")
    (folder / "category").write_text(category + "\n")
    (folder / "body.md").write_text(body)
    return folder


def run(env, cwd, *args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], cwd=cwd, env=env,
                          capture_output=True, text=True, timeout=120)


def calls(log):
    return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []


def created(log):
    return [c for c in calls(log) if any(a.startswith("query=mutation") for a in c)]


def test_publishes_to_the_plans_repo_with_the_text_unchanged(world):
    project, env, log = world
    folder = new_folder(project)
    done = run(env, project, "publish", str(folder))
    assert done.returncode == 0, done.stderr
    assert "D#12 in acme/plans" in done.stdout
    assert "name=plans" in calls(log)[0] and "owner=acme" in calls(log)[0]
    (mutation,) = created(log)
    assert f"title={TITLE}" in mutation and f"body={BODY}" in mutation
    assert "-F" not in mutation
    assert not folder.exists()
    assert list((project / ".discussion-outbox" / "sent").iterdir())


@pytest.mark.parametrize("config", [
    {},
    {"code_repo": "acme/code"},
    {"repo": "not-a-slug", "code_repo": "acme/code"},
])
def test_refused_when_the_config_names_no_plans_repo(world, config):
    project, env, log = world
    write_config(project, config)
    done = run(env, project, "publish", str(new_folder(project)))
    assert done.returncode == 1 and "no plans repo" in done.stderr
    assert not calls(log)


def test_refused_when_the_two_config_files_disagree(world):
    project, env, log = world
    (project / ".autonomous-team" / "project.json").write_text('{"repo": "acme/code"}')
    done = run(env, project, "publish", str(new_folder(project)))
    assert done.returncode == 1 and "different plans repos" in done.stderr
    assert not calls(log)


def test_an_agent_in_a_worktree_cannot_publish(world):
    project, env, log = world
    worktree = project.parent / "agent"
    git("worktree", "add", "-q", "--detach", str(worktree), cwd=project)
    folder = new_folder(worktree)
    done = run(env, worktree, "publish", str(folder))
    assert done.returncode == 1 and "main checkout" in done.stderr
    assert not calls(log)
    # The Team Lead finds it there and publishes it from the main checkout.
    assert str(folder) in run(env, project, "list").stdout
    assert run(env, project, "publish", str(folder)).returncode == 0


def test_refuses_a_link_a_duplicate_title_and_a_bad_status(world):
    project, env, log = world
    linked = new_folder(project, name="linked")
    (linked / "body.md").unlink()
    (linked / "body.md").symlink_to("/etc/hostname")
    assert "not a plain file" in run(env, project, "publish", str(linked)).stderr
    taken = new_folder(project, title="taken", name="taken")
    assert "already published as D#3" in run(env, project, "publish", str(taken)).stderr
    bare = new_folder(project, body="no status line\n", name="bare")
    assert "STATUS" in run(env, project, "publish", str(bare)).stderr
    assert "not a waiting" in run(env, project, "publish", str(project)).stderr
    assert not created(log)


def test_a_ready_spec_is_not_published_past_the_cloud_gate(world):
    project, env, log = world
    write_config(project, {"repo": "acme/plans", "cloud_bridge": {"operate": True}})
    done = run(env, project, "publish", str(new_folder(project)))
    assert done.returncode == 1 and "cloud_bridge.operate" in done.stderr
    assert not created(log)


def test_list_names_every_unposted_file(world):
    project, env, _ = world
    assert run(env, project, "list").stdout.strip() == "No unposted Discussion text."
    worktree = project.parent / "agent"
    git("worktree", "add", "-q", "--detach", str(worktree), cwd=project)
    folder = new_folder(worktree)
    (worktree / ".discussion-outbox" / "body.md").write_text("a Spec")
    (worktree / ".discussion-outbox" / "sent").mkdir()
    (worktree / ".discussion-outbox" / "sent" / "old.md").write_text("posted")
    out = run(env, project, "list").stdout
    assert str(folder) in out and str(worktree / ".discussion-outbox" / "body.md") in out
    assert "old.md" not in out


RULE = ("**A new idea gets a Spec first.** A new idea goes to `project-manager`, which writes the "
        "Discussion and the Spec. Publish it if it is new, show it to the person and wait for their "
        "yes. Only then start an `executor`, with `--discussion <N>`. Never write the Spec yourself "
        "in an executor's brief.")


@pytest.mark.parametrize("path", [
    "commands/start-the-day.md",
    ".claude/commands/start-the-day.md",
    "loop-bootstrap/team-lead-protocol.md",
    "loop-bootstrap/claude-section-layout2.md",
])
def test_every_instruction_a_team_lead_reads_has_the_same_rule(path):
    assert RULE in (ENGINE / path).read_text(encoding="utf-8")


def test_no_agent_card_says_it_creates_a_discussion():
    """createDiscussion may only be named where the text says it is blocked."""
    found = []
    for pattern in ("agents/*.md", ".claude/agents/*.md", "fx_engine/spawn_templates/**/*.tmpl",
                    "fx_engine/spawn_templates/**/*.md"):
        for card in ENGINE.glob(pattern):
            lines = card.read_text(encoding="utf-8").splitlines()
            for number, line in enumerate(lines):
                around = " ".join(lines[number:number + 2])
                if "createDiscussion" in line and "blocked" not in around:
                    found.append(f"{card.relative_to(ENGINE)}:{number + 1}")
    assert not found
