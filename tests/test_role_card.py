"""tests/test_role_card.py -- readers find .claude/agents/fx-<role>.md (layout 2).

Unit tests for fx_engine/role_card.py and scripts/lib/role-card.sh, plus one
end-to-end run on a real fresh layout-2 install in a temp repo: prompt_builder
for the executor and the fleet_register hook, with a gh stub that always fails
first on PATH (no real gh is ever reached).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_REPO))

from fx_engine import role_card  # noqa: E402


def _card(root: Path, kind: str, name: str) -> Path:
    p = root / ".claude" / kind / f"{name}.md"
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(f"---\nname: {name}\nmodel: sonnet\n---\n")
    return p


# --- Python resolver --------------------------------------------------------

def test_layout1_plain_name(tmp_path):
    plain = _card(tmp_path, "agents", "executor")
    assert role_card.agent_card_path("executor", tmp_path) == plain


def test_layout2_fx_name(tmp_path):
    fx = _card(tmp_path, "agents", "fx-executor")
    assert role_card.agent_card_path("executor", tmp_path) == fx


def test_both_present_fx_wins(tmp_path):
    _card(tmp_path, "agents", "executor")
    fx = _card(tmp_path, "agents", "fx-executor")
    assert role_card.agent_card_path("executor", tmp_path) == fx


def test_missing_returns_plain_path_that_does_not_exist(tmp_path):
    p = role_card.agent_card_path("executor", tmp_path)
    assert p == tmp_path / ".claude" / "agents" / "executor.md" and not p.exists()


def test_commands_follow_the_same_rule(tmp_path):
    _card(tmp_path, "commands", "start-the-day")
    assert role_card.command_path("start-the-day", tmp_path).name == "start-the-day.md"
    fx = _card(tmp_path, "commands", "fx-start-the-day")
    assert role_card.command_path("start-the-day", tmp_path) == fx


def test_agent_cards_maps_roles_fx_winning(tmp_path):
    _card(tmp_path, "agents", "executor")
    _card(tmp_path, "agents", "fx-executor")
    _card(tmp_path, "agents", "mine")
    got = role_card.agent_cards(tmp_path)
    assert got["executor"].name == "fx-executor.md" and got["mine"].name == "mine.md"


def test_project_root_layout_rule(tmp_path):
    eng2 = tmp_path / "proj" / ".fulcrumaxe" / "engine"
    assert role_card.project_root(eng2) == tmp_path / "proj"
    assert role_card.project_root(tmp_path / "engine") == tmp_path / "engine"


def test_rewrite_card_refs(tmp_path):
    _card(tmp_path, "agents", "fx-executor")
    out = role_card.rewrite_card_refs("see `.claude/agents/executor.md` and .claude/agents/other.md", tmp_path)
    assert ".claude/agents/fx-executor.md" in out and ".claude/agents/other.md" in out


# --- shell resolver ---------------------------------------------------------

def _sh(root: Path, role: str) -> str:
    lib = _REPO / "scripts" / "lib" / "role-card.sh"
    return subprocess.run(
        ["bash", "-c", f'source "{lib}" && fx_role_card_path "{role}" "{root}"'],
        capture_output=True, text=True, check=True,
    ).stdout.strip()


def test_shell_resolver_matches_python(tmp_path):
    assert _sh(tmp_path, "executor").endswith("/agents/executor.md")
    _card(tmp_path, "agents", "executor")
    assert _sh(tmp_path, "executor").endswith("/agents/executor.md")
    _card(tmp_path, "agents", "fx-executor")
    assert _sh(tmp_path, "executor").endswith("/agents/fx-executor.md")


# --- end to end on a fresh layout-2 install ---------------------------------

@pytest.fixture(scope="module")
def install(tmp_path_factory):
    work = tmp_path_factory.mktemp("l2")
    (work / "bin").mkdir()
    gh = work / "bin" / "gh"
    gh.write_text("#!/bin/sh\nexit 1\n")
    gh.chmod(0o755)
    proj = work / "proj"
    proj.mkdir()
    subprocess.run(["git", "-C", str(proj), "init", "-q"], check=True)
    (proj / "CLAUDE.md").write_text("# mine\n")
    subprocess.run(["git", "-C", str(proj), "add", "-A"], check=True)
    subprocess.run(["git", "-C", str(proj), "-c", "user.name=t", "-c", "user.email=t@t",
                    "commit", "-q", "-m", "base"], check=True)
    env = dict(os.environ, PATH=f"{work / 'bin'}:{os.environ['PATH']}",
               TMPDIR=str(work), BOOTSTRAP_SKIP_TEAMLOG="1")
    env.pop("LOOP_BOOTSTRAP_LAYOUT", None)
    r = subprocess.run(["bash", str(_REPO / "loop-bootstrap" / "bootstrap.sh"),
                        "--repo", "acme/widget", str(proj)],
                       env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert (proj / ".claude/agents/fx-executor.md").is_file()
    assert not (proj / ".claude/agents/executor.md").exists()
    cfg = proj / ".autonomous-team" / "config.json"
    data = json.loads(cfg.read_text()) if cfg.exists() else {}
    data.setdefault("project_name", "widget")
    cfg.parent.mkdir(exist_ok=True)
    cfg.write_text(json.dumps(data))
    return proj, env, work


def test_e2e_prompt_builder_executor_names_the_fx_card(install):
    proj, env, work = install
    engine = proj / ".fulcrumaxe" / "engine"
    code = ("from fx_engine.prompt_builder import SpawnPrompt;"
            "print(SpawnPrompt(role='executor', discussion=1, task_prompt='t').render())")
    env = dict(env, AUTONOMOUS_TEAM_REPO="acme/widget", PYTHONPATH=str(engine),
               AUTONOMOUS_TEAM_STATE_DIR=str(work / "state"))
    r = subprocess.run([sys.executable, "-c", code], cwd=proj, env=env,
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    assert ".claude/agents/fx-executor.md" in r.stdout
    assert ".claude/agents/executor.md" not in r.stdout
    assert role_card.agent_card_path("executor", proj).name == "fx-executor.md"


def test_e2e_fleet_register_hook_registers_from_the_project(install):
    proj, env, work = install
    engine = proj / ".fulcrumaxe" / "engine"
    fleet = work / "fleet"
    fleet.mkdir(exist_ok=True)
    env = dict(env, AUTONOMOUS_FLEET_STATE_DIR=str(fleet), PYTHONPATH=str(engine))
    env.pop("SANDBOX_MAIN_REPO_ROOT", None)
    payload = json.dumps({"tool_name": "Agent", "tool_input": {"subagent_type": "executor"},
                          "cwd": str(proj)})
    r = subprocess.run([sys.executable, str(engine / "hooks" / "fleet_register.py")],
                       input=payload, cwd=proj, env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    code = ("import fx_engine.fleet.concurrency as c, json;"
            "print(json.dumps([(a['project_name'], a['role']) for a in c.list_agents()]))")
    q = subprocess.run([sys.executable, "-c", code], cwd=proj, env=env,
                       capture_output=True, text=True)
    assert q.returncode == 0, q.stderr
    assert json.loads(q.stdout.strip().splitlines()[-1]) == [["widget", "executor"]]


# --- role_is_read_only reads the card through the resolver -------------------

def _read_only(lib: Path, role: str, env: dict, cwd: Path, repo_root: Path | None = None) -> int:
    env = dict(env)
    env.pop("REPO_ROOT", None)
    if repo_root is not None:
        env["REPO_ROOT"] = str(repo_root)  # what spawn-agent.sh exports: the engine dir
    return subprocess.run(
        ["bash", "-c", f'source "{lib}/role-capabilities.sh"; role_is_read_only {role}'],
        cwd=cwd, env=env, capture_output=True, text=True).returncode


def test_e2e_layout2_role_is_read_only_finds_fx_card(install):
    proj, env, work = install
    engine = proj / ".fulcrumaxe" / "engine"
    lib = engine / "scripts" / "lib"
    assert "read_only: true" in (proj / ".claude/agents/fx-code-reviewer.md").read_text()[:512]
    assert _read_only(lib, "code-reviewer", env, proj, engine) == 0
    assert _read_only(lib, "executor", env, proj, engine) != 0


def test_layout1_role_is_read_only_finds_plain_card():
    env = dict(os.environ)
    lib = _REPO / "scripts" / "lib"
    assert _read_only(lib, "code-reviewer", env, _REPO, _REPO) == 0
    assert _read_only(lib, "executor", env, _REPO, _REPO) != 0


def test_spawn_agent_reads_cards_through_the_resolver():
    src = (_REPO / "scripts" / "spawn-agent.sh").read_text()
    assert 'fx_role_card_path "$ROLE" "$PROJECT_ROOT"' in src
    assert '${REPO_ROOT}/.claude/agents/' not in src
