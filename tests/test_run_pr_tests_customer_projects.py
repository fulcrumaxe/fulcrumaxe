"""run-pr-tests.sh on an installed customer repo runs the project's own tests.

Each test builds a tiny git repo holding a copy of the script, commits the
PR's BASE state (`_commit`), applies the PR's changes, then runs the script
with --pr-head-sha / --pr-base-sha / --changed-files-from (no `gh` call) and
reads the JSON manifest. The gate (customer repo or not, and which command) is
read from the base: a PR cannot choose the command that gates it.
"""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parent.parent
LIB = ENGINE / "scripts" / "lib"
HELPER = LIB / "project_test_command.py"


def _git(root, *args):
    subprocess.run(["git", "-C", str(root), *args], check=True,
                   capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})


@pytest.fixture
def repo(tmp_path):
    root = tmp_path / "proj"
    (root / "scripts" / "lib").mkdir(parents=True)
    shutil.copy(ENGINE / "scripts" / "run-pr-tests.sh", root / "scripts")
    for name in ("repo-resolve.sh", "pr-base-derive.sh", "worktree-ground-check.sh", "project_test_command.py"):
        shutil.copy(LIB / name, root / "scripts" / "lib")
    _git(root, "init", "-q")
    return root


def _stamp(root):
    d = root / ".autonomous-team"
    d.mkdir(exist_ok=True)
    (d / "engine-install.json").write_text('{"layout": 1}')


def _commit(root):
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "--allow-empty", "-m", "fixture")
    return subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"],
                          capture_output=True, text=True, check=True).stdout.strip()


def _run(root, files, base="HEAD", extra_env=None):
    """Commit the head state and run. `base` is the sha of the PR's base commit
    (make it with _commit() before applying the PR's changes); "HEAD" means a
    PR with no changes to the gate; None means no --pr-base-sha at all."""
    if base == "HEAD":
        base = _commit(root)
    sha = _commit(root)
    flist = root.parent / "files.txt"
    flist.write_text("\n".join(files) + "\n")
    env = {**os.environ, "AUTONOMOUS_TEAM_REPO": "test/repo",
           "FLAKY_HISTORY_PATH": str(root.parent / "flaky.jsonl"),
           "RUN_PR_TESTS_PROJECT_TIMEOUT": "60", **(extra_env or {})}
    cmd = ["bash", str(root / "scripts" / "run-pr-tests.sh"), "1",
           "--pr-head-sha", sha, "--changed-files-from", str(flist)]
    if base:
        cmd += ["--pr-base-sha", base]
    p = subprocess.run(cmd, cwd=root, capture_output=True, text=True, env=env, timeout=120)
    out = p.stdout
    manifest = json.loads(out[out.rfind('{"routing"'):]) if '{"routing"' in out else None
    return p, manifest


needs_node = pytest.mark.skipif(shutil.which("node") is None or shutil.which("npm") is None,
                                reason="node/npm not installed")


def _node_project(root, passing):
    (root / "package.json").write_text(json.dumps(
        {"name": "x", "version": "1.0.0", "scripts": {"test": "node --test"}}))
    (root / "src").mkdir(exist_ok=True)
    (root / "src" / "a.js").write_text("exports.one = () => 1;\n")
    (root / "a.test.js").write_text(
        "const t = require('node:test'); const assert = require('node:assert');\n"
        "t('one', () => assert.strictEqual(require('./src/a').one(), %s));\n"
        % ("1" if passing else "2"))


@needs_node
def test_node_pass_base_and_head_commands_equal(repo):
    _stamp(repo)
    _node_project(repo, True)
    base = _commit(repo)
    (repo / "src" / "b.js").write_text("exports.two = () => 2;\n")
    p, m = _run(repo, ["src/b.js"], base=base)
    assert p.returncode == 0, p.stderr + p.stdout
    assert m["routing"] == [{"file": "src/b.js", "suite": "project-tests"}]
    assert [t["command"] for t in m["tests_run"]] == ["npm test"]
    assert m["tests_run"][0]["exit_code"] == 0
    assert m["project_tests"]["arm"] == "node"
    assert m["project_tests"]["gate_from"] == "base"


@needs_node
def test_node_fail(repo):
    _stamp(repo)
    _node_project(repo, True)
    base = _commit(repo)
    (repo / "a.test.js").write_text(
        "const t = require('node:test'); const assert = require('node:assert');\n"
        "t('one', () => assert.strictEqual(1, 2));\n")
    p, m = _run(repo, ["a.test.js"], base=base)
    assert p.returncode not in (0, 6)
    assert m["tests_run"][0]["exit_code"] != 0


def test_node_lockfile_selects_install_and_tool(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    cases = [("package-lock.json", ["npm", "ci"], "npm"),
             ("pnpm-lock.yaml", ["pnpm", "install", "--frozen-lockfile"], "pnpm"),
             ("yarn.lock", ["yarn", "install", "--frozen-lockfile"], "yarn")]
    for lock, install, tool in cases:
        for other in ("package-lock.json", "pnpm-lock.yaml", "yarn.lock"):
            (repo / other).unlink(missing_ok=True)
        (repo / lock).write_text("")
        sha = _commit(repo)
        d = json.loads(subprocess.run(
            [sys.executable, "-I", str(HELPER), str(repo), "--base", sha, "json"],
            capture_output=True, text=True, check=True).stdout)
        assert d["install"] == install and d["test"] == [tool, "test"]


def test_npm_placeholder_is_no_tests(repo):
    _stamp(repo)
    (repo / "package.json").write_text(json.dumps(
        {"scripts": {"test": 'echo "Error: no test specified" && exit 1'}}))
    p, m = _run(repo, ["src/a.js"])
    assert p.returncode == 0
    assert m["routing"] == [{"file": "src/a.js", "suite": None}]
    assert m["tests_run"] == []
    assert m["project_tests"]["detected"] is False
    assert "declares no tests" in p.stderr


def test_python_project(repo):
    _stamp(repo)
    (repo / "tests").mkdir()
    (repo / "tests" / "test_a.py").write_text("def test_a():\n    assert True\n")
    p, m = _run(repo, ["pkg/a.py"])
    assert p.returncode == 0, p.stderr + p.stdout
    assert m["routing"][0]["suite"] == "project-tests"
    assert m["tests_run"][0]["command"] == "python3 -m pytest -q"
    assert m["project_tests"]["arm"] == "python"


def test_python_project_failing(repo):
    _stamp(repo)
    (repo / "pytest.ini").write_text("[pytest]\n")
    (repo / "test_b.py").write_text("def test_b():\n    assert False\n")
    p, m = _run(repo, ["b.py"])
    assert p.returncode == 1
    assert m["tests_run"][0]["exit_code"] == 1


def test_config_override_wins_over_package_json_and_gets_scratch_env(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"exit 1"}}')
    (repo / ".autonomous-team" / "config.json").write_text(json.dumps(
        {"tests": {"command": [
            "sh", "-c",
            "echo $AUTONOMOUS_TEAM_STATE_DIR > state.txt; echo \"${GATE1_NO_GH}|${MY_TOKEN-unset}|${GH_TOKEN-unset}\" > env.txt"]}}))
    # As in a bash built without completion, where compgen does not exist.
    p, m = _run(repo, ["x.txt"], extra_env={
        "MY_TOKEN": "secret", "GH_TOKEN": "secret2", "BASH_FUNC_compgen%%": "() { return 127; }"})
    assert p.returncode == 0, p.stderr
    assert m["project_tests"]["arm"] == "config"
    assert (repo / "state.txt").read_text().strip() not in ("", str(Path.home()))
    # no gh credential reaches the project command
    assert (repo / "env.txt").read_text().strip() == "1|unset|unset"


def test_project_exit_6_is_reported_as_1(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["sh", "-c", "exit 6"]}}))
    p, m = _run(repo, ["x.txt"])
    assert p.returncode == 1
    assert m["tests_run"][0]["exit_code"] == 6


def test_install_and_test_share_one_timeout_budget(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(json.dumps(
        {"tests": {"install": ["sleep", "3"], "command": ["sleep", "30"]}}))
    p, m = _run(repo, ["x.txt"], extra_env={"RUN_PR_TESTS_PROJECT_TIMEOUT": "5"})
    install, test = m["tests_run"]
    assert install["exit_code"] == 0
    assert test["timed_out"] is True
    assert test["duration_seconds"] <= 4


def test_config_command_must_be_argv_list(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": "npm test"}}))
    p, m = _run(repo, ["x.txt"])
    assert p.returncode == 1
    assert "argv list" in p.stderr
    # The receipt carries it, so the merge can say why it refuses.
    assert m["partial"] is True and m["project_tests"]["gate_unreadable"] is True
    assert m["tests_run"] == [] and "Traceback" not in p.stderr


def test_no_tests_at_all_keeps_unrouted_and_says_so(repo):
    _stamp(repo)
    (repo / "README.md").write_text("hi\n")
    p, m = _run(repo, ["README.md"])
    assert p.returncode == 0
    assert m["routing"] == [{"file": "README.md", "suite": None}]
    assert m["tests_run"] == []
    assert 'no suite claims: "README.md"' in p.stderr
    assert "declares no tests" in p.stderr
    assert m["project_tests"]["detected"] is False


def test_no_base_sha_keeps_project_mode_off(repo):
    _stamp(repo)
    _node_project(repo, True)
    # gh cannot answer: the runner's own base lookup fails closed
    p, m = _run(repo, ["src/a.js"], base=None, extra_env=_failing_gh(repo))
    assert m["routing"] == [{"file": "src/a.js", "suite": None}]
    assert m["tests_run"] == []
    assert "project tests off" in p.stderr


# ---- the PR must not choose its own gate -----------------------------------

def test_engine_repo_pr_adding_stamp_and_command_changes_nothing(repo):
    # Base: an engine-shaped repo (no stamp). The PR adds the stamp, a
    # tests.command ["true"], and edits a .py trust module.
    (repo / "scripts" / "lib" / "gate_mod.py").write_text("X = 1\n")
    base = _commit(repo)
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    (repo / "scripts" / "lib" / "gate_mod.py").write_text("X = 2\n")
    files = [".autonomous-team/engine-install.json", ".autonomous-team/config.json",
             "scripts/lib/gate_mod.py"]
    p, m = _run(repo, files, base=base)
    assert "project_tests" not in m
    assert m["tests_run"] == []
    assert [r["suite"] for r in m["routing"]] == [None, None, None]


@needs_node
def test_customer_pr_changing_scripts_test_to_true_is_unrouted(repo):
    _stamp(repo)
    _node_project(repo, False)  # base: a failing suite
    base = _commit(repo)
    (repo / "package.json").write_text(json.dumps({"scripts": {"test": "true"}}))
    p, m = _run(repo, ["package.json", "src/a.js"], base=base)
    assert m["tests_run"] == []
    assert [r["suite"] for r in m["routing"]] == [None, None]
    assert "changes its own test command" in p.stderr


def test_customer_pr_changing_tests_command_is_unrouted(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["false"]}}))
    base = _commit(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    p, m = _run(repo, [".autonomous-team/config.json", "x.txt"], base=base)
    assert m["tests_run"] == []
    assert [r["suite"] for r in m["routing"]] == [None, None]
    assert "a person must merge it" in p.stderr


def test_customer_pr_removing_the_stamp_is_unrouted(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["false"]}}))
    base = _commit(repo)
    (repo / ".autonomous-team" / "engine-install.json").unlink()
    p, m = _run(repo, ["x.txt"], base=base)
    assert m["tests_run"] == []
    assert m["routing"][0]["suite"] is None


def test_engine_owned_paths_keep_engine_routing(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    (repo / ".autonomous-team" / "engine-files.json").write_text(json.dumps(
        {"schema": 1, "files": [{"path": "scripts/lib/gate_mod.py", "sha256": "0" * 64}]}))
    (repo / "scripts" / "lib" / "gate_mod.py").write_text("X = 1\n")
    base = _commit(repo)
    (repo / "scripts" / "lib" / "gate_mod.py").write_text("X = 2\n")
    (repo / "src.txt").write_text("mine\n")
    p, m = _run(repo, ["scripts/lib/gate_mod.py", "src.txt"], base=base)
    by_file = {r["file"]: r["suite"] for r in m["routing"]}
    # the project's own file is covered by the project suite; the engine-owned
    # .py trust module is not (it stays null, so the receipt check rejects it)
    assert by_file == {"scripts/lib/gate_mod.py": None, "src.txt": "project-tests"}


def test_engine_repo_routing_unchanged(repo):
    # No stamp at base: the engine's own layout. A package.json with a real
    # test script must NOT be picked up, and the manifest has no project_tests.
    (repo / "package.json").write_text('{"scripts":{"test":"exit 1"}}')
    (repo / "tests").mkdir()
    (repo / "tests" / "test_x.sh").write_text("exit 0\n")
    p, m = _run(repo, ["package.json", "tests/test_x.sh", "src/a.js"])
    assert "project_tests" not in m
    assert m["routing"] == [
        {"file": "package.json", "suite": None},
        {"file": "tests/test_x.sh", "suite": "bash tests/test_x.sh"},
        {"file": "src/a.js", "suite": None},
    ]
    assert [t["command"] for t in m["tests_run"]] == ["bash tests/test_x.sh"]


# ---- round 3: no receipt can authorize a changed gate; tool config ---------

CHECK_LIB = ENGINE / "scripts" / "lib" / "gate1-receipt-check.sh"


def _decide(manifest):
    """Feed the runner's manifest to the real receipt check (_g1rc_decide)
    and return its state (first output line)."""
    mt = manifest["measured_tree"]
    receipt = {
        "schema": 1,
        "caller": {
            "pr": 1, "repo": "test/repo", "pr_head_sha": mt["pr_head_sha"],
            "tree_root": mt["path"], "gate1_runner_copy": "/tmp/op/scripts/run-pr-tests.sh",
            "gate1_containment": "NONE (same-uid)",
            "containment_probes": {"gh-credential": "NOT-DENIED", "state-dir": "NOT-DENIED",
                                   "operator-checkout-write": "NOT-DENIED", "network": "NOT-DENIED"},
            "containment_verdict": "UNCONTAINED",
            "env": {"AUTONOMOUS_TEAM_REPO": "test/repo", "AUTONOMOUS_TEAM_STATE_DIR": "/tmp/x",
                    "seed_files": {".autonomous-team/config.json": False,
                                   ".autonomous-team/project.json": False}},
            "written_at": "2026-01-01T00:00:00Z", "receipt_path": "/tmp/fake-receipt.json",
        },
        "head_reported": {k: manifest.get(k, False if k == "partial" else [])
                          for k in ("routing", "tests_run", "partial", "measured_tree")},
    }
    ledger = Path(mt["path"]).parent / "ledger.json"
    ledger.write_text('{"note":"t","ledger":{}}')
    out = subprocess.run(
        ["bash", "-c", 'source "$1"; _g1rc_decide "$2" 1 "$3" "$4" "Gate 1: PASS" test/repo',
         "x", str(CHECK_LIB), json.dumps(receipt), mt["pr_head_sha"], str(ledger)],
        capture_output=True, text=True)
    return out.stdout.splitlines()[0] if out.stdout else out.stderr


def test_changed_gate_cannot_be_authorized_by_the_receipt_check(repo):
    # rx345-B: the PR changes tests.command AND touches tests/test_a.py, which
    # engine routing alone would send to pytest and authorize.
    _stamp(repo)
    (repo / "tests").mkdir()
    (repo / "tests" / "test_a.py").write_text("def test_a():\n    assert True\n")
    base = _commit(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    (repo / "tests" / "test_a.py").write_text("def test_a():\n    assert 1 == 1\n")
    p, m = _run(repo, [".autonomous-team/config.json", "tests/test_a.py"], base=base)
    assert m["tests_run"] == []
    assert [r["suite"] for r in m["routing"]] == [None, None]
    assert m["partial"] is True
    assert p.returncode != 0
    assert _decide(m) != "ok"


def test_unchanged_gate_control_is_authorized(repo):
    # The same receipt builder accepts a normal project run (so the refusal
    # above is the gate-change rule, not a broken builder).
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    base = _commit(repo)
    (repo / "x.txt").write_text("x\n")
    p, m = _run(repo, ["x.txt"], base=base)
    assert p.returncode == 0
    assert _decide(m) == "ok"


@needs_node
def test_npmrc_script_shell_override_is_a_gate_change(repo):
    # rx345-C: the PR adds .npmrc script-shell=true and breaks the test.
    _stamp(repo)
    _node_project(repo, True)
    base = _commit(repo)
    (repo / ".npmrc").write_text("script-shell=true\n")
    (repo / "a.test.js").write_text(
        "const t = require('node:test'); const assert = require('node:assert');\n"
        "t('one', () => assert.strictEqual(1, 2));\n")
    p, m = _run(repo, [".npmrc", "a.test.js"], base=base)
    assert m["tests_run"] == []
    assert m["partial"] is True
    assert ".npmrc" in p.stderr
    assert _decide(m) != "ok"


@pytest.mark.parametrize("name", [".yarnrc", ".yarnrc.yml", ".pnpmfile.cjs",
                                  "pnpm-workspace.yaml", "pytest.ini", "setup.cfg",
                                  "pyproject.toml", "conftest.py"])
def test_tool_config_change_is_a_gate_change(repo, name):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    (repo / name).write_text("a\n")
    base = _commit(repo)
    (repo / name).write_text("b\n")
    p, m = _run(repo, [name], base=base)
    assert m["partial"] is True and m["tests_run"] == []


def test_base_sha_must_be_40_hex(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": ["true"]}}))
    _commit(repo)
    p, m = _run(repo, ["x.txt"], base="abc123")
    assert m["tests_run"] == []
    assert "40 hex" in p.stderr


def test_gh_has_no_stored_credential_in_the_project_command(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(json.dumps(
        {"tests": {"command": ["sh", "-c", "ls -A \"$GH_CONFIG_DIR\" | wc -l > cfg.txt"]}}))
    base = _commit(repo)
    (repo / "x.txt").write_text("x\n")
    p, m = _run(repo, ["x.txt"], base=base, extra_env={"GH_CONFIG_DIR": "/nonexistent-real"})
    assert p.returncode == 0, p.stderr
    assert (repo / "cfg.txt").read_text().strip() == "0"


def _failing_gh(root):
    bindir = root.parent / "failbin"
    bindir.mkdir(exist_ok=True)
    gh = bindir / "gh"
    gh.write_text("#!/usr/bin/env bash\nexit 1\n")
    gh.chmod(0o755)
    return {"PATH": f"{bindir}:{os.environ['PATH']}"}


def _fake_gh(root, base_sha, base_ref="main", default_ref="main", default_tip=None,
             pr_view_log=None):
    """gh stub: ONE `pr view --json baseRefOid,baseRefName` answers a tab pair
    (what the real --jq prints); the default branch tip comes from the
    branches endpoint only (a commits/ endpoint answers nothing)."""
    bindir = root.parent / "fakebin"
    bindir.mkdir(exist_ok=True)
    gh = bindir / "gh"
    tip = base_sha if default_tip is None else default_tip
    log = f'echo "$a" >> {pr_view_log}\n' if pr_view_log else ""
    gh.write_text(
        "#!/usr/bin/env bash\n"
        'a="$*"\n'
        + log +
        'case "$a" in\n'
        '  *"pr view"*baseRefOid*baseRefName*) printf "%%s\\t%%s\\n" "%s" "%s";;\n'
        '  *"pr view"*) exit 1;;\n'
        '  *defaultBranchRef*) echo %s;;\n'
        '  *repos/*/branches/*) echo %s;;\n'
        '  *) exit 1;;\n'
        "esac\n" % (base_sha, base_ref, default_ref, tip))
    gh.chmod(0o755)
    return {"PATH": f"{bindir}:{os.environ['PATH']}"}


@needs_node
def test_bare_call_derives_base_and_routes_project_tests(repo):
    _stamp(repo)
    _node_project(repo, True)
    base = _commit(repo)
    (repo / "src" / "b.js").write_text("exports.two = () => 2;\n")
    p, m = _run(repo, ["src/b.js"], base=None, extra_env=_fake_gh(repo, base))
    assert p.returncode == 0, p.stderr + p.stdout
    assert m["routing"] == [{"file": "src/b.js", "suite": "project-tests"}]
    assert m["project_tests"]["arm"] == "node"


def test_bare_call_fails_closed_when_base_lookup_fails(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    _commit(repo)
    (repo / "x.js").write_text("1\n")
    env = _fake_gh(repo, "")  # gh answers an empty base
    p, m = _run(repo, ["x.js"], base=None, extra_env=env)
    assert m["routing"] == [{"file": "x.js", "suite": None}]
    assert m["tests_run"] == []


def test_stacked_bare_call_reads_gate_from_default_branch_not_pr_base(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    base = _commit(repo)
    (repo / "x.js").write_text("1\n")
    # gh says the PR targets another branch; the default tip is `base`
    env = _fake_gh(repo, "0" * 40, base_ref="feature", default_tip=base)
    p, m = _run(repo, ["x.js"], base=None, extra_env=env)
    assert m["routing"] == [{"file": "x.js", "suite": "project-tests"}]


def test_base_oid_not_default_tip_fails_closed(repo):
    """CWE-367: the pair says base branch == default but the oid is some other
    commit (an author-controlled one). Project mode must stay off, never ok."""
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    real_tip = _commit(repo)
    # the author's own commit: a neutered test command
    (repo / "package.json").write_text('{"scripts":{"test":"true"}}')
    evil = _commit(repo)
    (repo / "x.js").write_text("1\n")
    env = _fake_gh(repo, evil, base_ref="main", default_ref="main", default_tip=real_tip)
    p, m = _run(repo, ["x.js"], base=None, extra_env=env)
    assert m["routing"] == [{"file": "x.js", "suite": None}]
    assert m["tests_run"] == []
    assert "project_tests" not in m or m["project_tests"].get("arm") in (None, "none")


def test_base_derived_with_one_pr_view_call(repo, tmp_path):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    base = _commit(repo)
    (repo / "x.js").write_text("1\n")
    log = tmp_path / "gh.log"
    env = _fake_gh(repo, base, pr_view_log=log)
    _run(repo, ["x.js"], base=None, extra_env=env)
    calls = [ln for ln in log.read_text().splitlines() if ln.startswith("pr view")]
    assert len(calls) == 1 and "baseRefOid,baseRefName" in calls[0]
    assert not any("commits/" in ln for ln in log.read_text().splitlines())


@needs_node
def test_no_pr_base_suppresses_derivation_while_gh_works(repo):
    _stamp(repo)
    _node_project(repo, True)
    base = _commit(repo)
    (repo / "src" / "b.js").write_text("exports.two = () => 2;\n")
    sha = _commit(repo)
    flist = repo.parent / "files.txt"
    flist.write_text("src/b.js\n")
    env = {**os.environ, "AUTONOMOUS_TEAM_REPO": "test/repo",
           "FLAKY_HISTORY_PATH": str(repo.parent / "flaky.jsonl"),
           **_fake_gh(repo, base)}
    p = subprocess.run(["bash", str(repo / "scripts" / "run-pr-tests.sh"), "1",
                        "--pr-head-sha", sha, "--changed-files-from", str(flist),
                        "--no-pr-base"], cwd=repo, capture_output=True, text=True,
                       env=env, timeout=120)
    out = p.stdout
    m = json.loads(out[out.rfind('{"routing"'):])
    assert m["routing"] == [{"file": "src/b.js", "suite": None}]
    assert m["tests_run"] == []
