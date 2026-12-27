"""A new Discussion is written by an agent and published by the Team Lead.

scripts/publish-discussions.py runs against a gh stand-in in a throwaway project; the
last tests read the agent cards and instructions as text.
"""
import ast
import json
import os
import re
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
elif any("discussion(number:12)" in a for a in sys.argv):
    print(json.dumps({{"data": {{"repository": {{"discussion": {{
        "id": "D_12", "url": "u/12", "title": "Twelve", "body": os.environ["GH_BODY"]}}}}}}}}))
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
    # The file said SPEC_READY; nothing is published as ready.
    assert f"title={TITLE}" in mutation
    assert f"body={BODY.replace('STATUS:SPEC_READY', 'STATUS:DISCUSSING')}" in mutation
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


SHOWN = "<!-- STATUS:DISCUSSING SINCE:2026-01-01T00:00:00Z BLOCKED-BY:#4 -->\n\nthe Spec\n"


def test_ready_notes_the_yes_and_then_sets_the_status(world):
    project, env, log = world
    done = run(dict(env, GH_BODY=SHOWN), project, "ready", "12")
    assert done.returncode == 0, done.stderr
    comment, update = created(log)
    assert any("addDiscussionComment" in a for a in comment)
    assert any(a.startswith("body=The person agreed to this Spec.") for a in comment)
    assert any("updateDiscussion" in a for a in update)
    (body,) = [a for a in update if a.startswith("body=")]
    assert "STATUS:SPEC_READY" in body and "BLOCKED-BY:#4" in body and body.endswith("the Spec\n")


@pytest.mark.parametrize("why, config, body", [
    ("cloud_bridge.operate", {"repo": "acme/plans", "cloud_bridge": {"operate": True}}, SHOWN),
    ("has status", {"repo": "acme/plans"}, SHOWN.replace("DISCUSSING", "DONE")),
    ("has status", {"repo": "acme/plans"}, "no status line\n"),
])
def test_ready_is_refused(world, why, config, body):
    project, env, log = world
    write_config(project, config)
    done = run(dict(env, GH_BODY=body), project, "ready", "12")
    assert done.returncode == 1 and why in done.stderr
    assert not created(log)


def test_an_agent_in_a_worktree_cannot_mark_ready(world):
    project, env, log = world
    worktree = project.parent / "agent"
    git("worktree", "add", "-q", "--detach", str(worktree), cwd=project)
    done = run(dict(env, GH_BODY=SHOWN), worktree, "ready", "12")
    assert done.returncode == 1 and "main checkout" in done.stderr
    assert not calls(log)


@pytest.mark.parametrize("ignore_file", [".gitignore", "loop-bootstrap/templates/.gitignore.template"])
def test_private_text_is_ignored_but_the_worktree_is_not_unchanged(world, ignore_file):
    project, _, _ = world
    (project / ".gitignore").write_text((ENGINE / ignore_file).read_text(encoding="utf-8"))
    git("add", ".gitignore", cwd=project)
    git("commit", "-q", "-m", "ignore", cwd=project)
    new_folder(project)
    (project / ".discussion-outbox" / "body.md").write_text("private")
    (project / ".discussion-outbox" / "waiting").write_text("text waits here\n")
    out = subprocess.run(["git", "status", "--porcelain", "--untracked-files=all", "--", ".discussion-outbox"],
                         cwd=project, check=True, capture_output=True, text=True).stdout
    assert out.split("\n") == ["?? .discussion-outbox/waiting", ""]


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
    # What the project-manager card does after posting a file itself.
    (worktree / ".discussion-outbox" / "body.md").rename(worktree / ".discussion-outbox" / "sent" / "body-1.md")
    assert "body" not in run(env, project, "list").stdout


def test_a_draft_copied_by_hand_is_listed_once_and_both_are_put_away(world):
    project, env, _ = world
    worktree = project.parent / "agent"
    git("worktree", "add", "-q", "--detach", str(worktree), cwd=project)
    theirs, mine = new_folder(worktree), new_folder(project)
    out = run(env, project, "list").stdout
    assert "(1)" in out and "1 other folder" in out
    assert run(env, project, "publish", str(mine)).returncode == 0
    assert not theirs.exists() and not mine.exists()


def test_a_linked_outbox_is_not_followed(world):
    project, env, log = world
    elsewhere = project.parent / "elsewhere"
    elsewhere.mkdir()
    (elsewhere / "comment.md").write_text("not this project's")
    (project / ".discussion-outbox").symlink_to(elsewhere)
    done = run(env, project, "post", "7", str(project / ".discussion-outbox" / "comment.md"))
    assert "not a waiting" in done.stderr
    assert not created(log)
    assert "Skipped, because it is a link" in run(env, project, "list").stdout


def test_post_refuses_what_a_linked_comment_leads_to(world):
    project, env, log = world
    target = project.parent / "elsewhere.d" / "comment.md"
    target.parent.mkdir()
    target.write_text("not this project's")
    (project / ".discussion-outbox").mkdir()
    (project / ".discussion-outbox" / "comment.md").symlink_to(target)
    for given in (target, project / ".discussion-outbox" / "comment.md"):
        assert run(env, project, "post", "7", str(given)).returncode != 0
    assert not created(log)


def waiting_file(project, name, text):
    worktree = project.parent / "agent"
    git("worktree", "add", "-q", "--detach", str(worktree), cwd=project)
    path = worktree / ".discussion-outbox" / name
    path.parent.mkdir()
    path.write_text(text)
    return path


@pytest.mark.parametrize("name", ["comment.md", "body.md"])
def test_post_puts_a_waiting_file_on_an_existing_discussion(world, name):
    project, env, log = world
    path = waiting_file(project, name, SHOWN.replace("DISCUSSING", "SPEC_READY"))
    done = run(dict(env, GH_BODY=SHOWN), project, "post", "12", str(path))
    assert done.returncode == 0, done.stderr
    assert done.stdout.startswith("D#12 is 'Twelve'")
    (call,) = created(log)
    (body,) = [a for a in call if a.startswith("body=")]
    # A body never arrives ready; a comment is passed on as it is.
    assert ("STATUS:DISCUSSING" in body) == (name == "body.md")
    assert not path.exists()


@pytest.mark.parametrize("why, shown, text", [
    ("not DISCUSSING", SHOWN.replace("DISCUSSING", "SPEC_READY"), SHOWN),
    ("drops that", SHOWN, SHOWN.replace(" BLOCKED-BY:#4", "")),
    ("not DISCUSSING", SHOWN.replace("DISCUSSING", "IMPLEMENTING"), SHOWN),
    ("not DISCUSSING", "<!-- STATUS: DONE -->\n", SHOWN),
    # Lines another reader could take for SPEC_READY.
    ("the first line of", SHOWN, "<!-- STATUS:DISCUSSING SINCE:x --> <!-- STATUS:SPEC_READY SINCE:x -->\n"),
    ("the first line of", SHOWN, "<!-- STATUS:DISCUSSING SINCE:<!--STATUS:SPEC_READY-->\n"),
    ("the first line of", SHOWN, "<!-- STATUS:DISCUSSING SINCE:<!--STATUS:SPEC_READY -->\n"),
])
def test_post_leaves_a_body_it_may_not_write(world, why, shown, text):
    project, env, log = world
    path = waiting_file(project, "body.md", text)
    done = run(dict(env, GH_BODY=shown), project, "post", "12", str(path))
    assert done.returncode == 1 and why in done.stderr, done.stderr
    assert not created(log) and path.exists()


RULE = ("**The order of work** (its steps are in {where}): a Discussion with its tag; for "
        "`[Critical]` and `[Feature]` the consensus panel, which you start; then `project-manager`, "
        "which writes the Spec (`[Small]`, `[Bug]` and `[Doc]`: alone, without a panel); the person's "
        "yes; build; review; gate; merge. Publish a new Discussion, show the Spec to the person and "
        "wait for their yes. After their yes, mark it ready (`python3 scripts/publish-discussions.py "
        "ready <N>`), and only then start an `executor`: `bash scripts/spawn-agent.sh --role executor "
        "--discussion <N> --task-prompt \"<what to build>\"`. Never write the Spec yourself in an "
        "executor's brief.")


@pytest.mark.parametrize("path,where", [
    ("commands/start-the-day.md", "the Team Lead protocol"),
    (".claude/commands/start-the-day.md", "the Team Lead protocol"),
    ("loop-bootstrap/claude-section-layout2.md", "the protocol below"),
])
def test_every_short_form_of_the_order_of_work_is_the_same(path, where):
    # The CLAUDE.md section is not rewritten by the installer, so it names the installed paths.
    rule = RULE.replace("{where}", where)
    if "layout2" in path:
        rule = rule.replace("scripts/", ".fulcrumaxe/engine/scripts/")
    assert rule in (ENGINE / path).read_text(encoding="utf-8")


def test_the_protocol_has_the_order_of_work_in_order():
    text = (ENGINE / "loop-bootstrap/team-lead-protocol.md").read_text(encoding="utf-8")
    section = text.split("### The order of work", 1)[1].split("\n### ", 1)[0]
    steps = ["**The idea becomes a Discussion", "**Consensus panel", "**The Spec.**",
             "**The person's yes.**", "**Build.**", "**Review.**", "**The gate.**", "**Merge**",
             "**Docs and closing.**"]
    places = [section.index(step) for step in steps]
    assert places == sorted(places)
    assert "python3 scripts/publish-discussions.py ready <N>" in section
    assert 'bash scripts/spawn-agent.sh --role executor --discussion <N> --task-prompt "<what to build>"' in section


def test_every_script_and_subcommand_the_protocol_names_exists():
    text = (ENGINE / "loop-bootstrap/team-lead-protocol.md").read_text(encoding="utf-8")
    scripts = {p.name: p for p in (ENGINE / "scripts").rglob("*") if p.suffix in (".sh", ".py")}
    code = "\n".join(re.findall(r"```[a-z]*\n(.*?)```", text, re.S)
                     + re.findall(r"`([^`\n]+)`", re.sub(r"```.*?```", "", text, flags=re.S)))
    for path in re.findall(r"\bscripts/[\w./-]+\.(?:sh|py)\b", code):
        # A few scripts reach an install from loop-bootstrap/scripts/.
        assert (ENGINE / path).is_file() or (ENGINE / "loop-bootstrap" / path).is_file(), path
    named = set(re.findall(r"([\w-]+\.(?:sh|py))[ \t]+([a-z][a-z-]*)\b", code))
    assert ("code-plane-pr.sh", "push") in named
    for script, sub in sorted(named):
        source = scripts[script].read_text(encoding="utf-8")
        assert re.search(rf"""^\s*{sub}\)|["']{sub}["']""", source, re.M), f"{script} {sub}"


def test_no_test_file_exits_while_it_is_imported():
    """One such file stops the whole pytest run before any test."""
    def exits(node):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            return False
        if isinstance(node, ast.If) and "__main__" in ast.dump(node.test):
            return False
        if isinstance(node, ast.Call) and ast.unparse(node.func) in ("sys.exit", "os._exit", "exit"):
            return True
        if isinstance(node, ast.Raise) and "SystemExit" in ast.dump(node):
            return True
        return any(exits(child) for child in ast.iter_child_nodes(node))

    files = [f for folder in ("tests", "fx_engine", "scripts") for f in (ENGINE / folder).rglob("test_*.py")]
    assert not [str(f.relative_to(ENGINE)) for f in files if exits(ast.parse(f.read_bytes()))]


WAITING = ("Whenever you write anything under `.discussion-outbox/`, also write the current time and the Discussion's number (if it has one) into "
           "`.discussion-outbox/waiting`: git ignores the rest of that folder, and without that file your "
           "worktree looks unchanged and can be removed with your text in it.")


def test_whatever_names_the_outbox_also_says_to_write_waiting():
    named = []
    for pattern in ("agents/*.md", ".claude/agents/*.md", "fx_engine/spawn_templates/**/*.tmpl",
                    "fx_engine/spawn_templates/**/*.md"):
        for card in ENGINE.glob(pattern):
            text = card.read_text(encoding="utf-8")
            if ".discussion-outbox" in text:
                named.append(card.relative_to(ENGINE))
                assert WAITING in text, str(card.relative_to(ENGINE))
    assert len(named) >= 27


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
