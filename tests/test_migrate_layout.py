"""bootstrap.sh --migrate-layout and update-apply.sh --migrate-layout (NS-B5).

Real bootstrap runs into throwaway git repos, no network (gh is a stub that
fails). One layout 1 install is built once and copied for each case; every
bootstrap run takes tens of seconds, so the cases share it.
"""
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
BOOTSTRAP = ROOT / "loop-bootstrap" / "bootstrap.sh"
UPDATE_APPLY_SRC = ROOT / "scripts" / "update-apply.sh"
SLUG = "acme/widget"
ENGINE = ".fulcrumaxe/engine"


@pytest.fixture(scope="module")
def env(tmp_path_factory):
    base = tmp_path_factory.mktemp("migrate-env")
    (base / "bin").mkdir()
    gh = base / "bin" / "gh"
    gh.write_text("#!/bin/sh\nexit 1\n")
    gh.chmod(0o755)
    e = dict(os.environ, PATH=f"{base / 'bin'}:{os.environ['PATH']}", BOOTSTRAP_SKIP_TEAMLOG="1",
             AUTONOMOUS_FLEET_STATE_DIR=str(base / "fleet"), TMPDIR=str(base))
    for k in ("LOOP_BOOTSTRAP_LAYOUT", "FX_LAYOUT", "FX_PROJECT_ROOT", "FX_ENGINE_DIR",
              "FX_MIGRATE_FAIL_AFTER", "FX_MIGRATE_KILL_AFTER"):
        e.pop(k, None)
    return e


def git(repo, *a):
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *a], check=True,
                   capture_output=True)


def boot(repo, env, *flags, extra=None):
    return subprocess.run(["bash", str(BOOTSTRAP), "--repo", SLUG, *flags, str(repo)], env={**env, **(extra or {})},
                          capture_output=True, text=True)


def fresh_repo(path):
    (path / "scripts").mkdir(parents=True)
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    (path / "CLAUDE.md").write_text("# my project\n")
    (path / "scripts" / "deploy.sh").write_text("echo mine\n")
    git(path, "add", "-A")
    git(path, "commit", "-qm", "base")


def snap(root):
    """path -> digest of everything but .git and the install stamp's clock."""
    out = {}
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x != ".git"]
        for n in files + [x for x in dirs if os.path.islink(os.path.join(d, x))]:
            p = Path(d) / n
            rel = str(p.relative_to(root))
            if rel.endswith("engine-install.json"):
                continue
            out[rel] = ("link:" + os.readlink(p)) if p.is_symlink() else hashlib.sha256(p.read_bytes()).hexdigest()
    return out


def stamp(repo):
    return json.loads((repo / ".autonomous-team" / "engine-install.json").read_text()).get("layout", 1)


@pytest.fixture(scope="module")
def l1(tmp_path_factory, env):
    repo = tmp_path_factory.mktemp("l1") / "repo"
    fresh_repo(repo)
    r = boot(repo, env, "--layout", "1")
    assert r.returncode == 0, r.stdout + r.stderr
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", "install engine")
    return repo


@pytest.fixture
def work(l1, tmp_path):
    dst = tmp_path / "repo"
    shutil.copytree(l1, dst, symlinks=True)
    return dst


@pytest.fixture(scope="module")
def migrated(l1, tmp_path_factory, env):
    """The layout 1 install, edited in one engine file, migrated once."""
    repo = tmp_path_factory.mktemp("done") / "repo"
    shutil.copytree(l1, repo, symlinks=True)
    with open(repo / "scripts" / "coldstart.sh", "a") as f:
        f.write("# my local edit\n")
    git(repo, "commit", "-qam", "edit")
    before = snap(repo)
    r = boot(repo, env, "--migrate-layout")
    assert r.returncode == 0, r.stdout + r.stderr
    return repo, before, r


def test_layout1_moves_to_layout2_and_keeps_edits(migrated):
    repo, before, r = migrated
    assert stamp(repo) == 2
    # the user's edit to an engine file is where it was, byte for byte
    assert (repo / "scripts" / "coldstart.sh").read_bytes().endswith(b"# my local edit\n")
    assert before["scripts/coldstart.sh"] == snap(repo)["scripts/coldstart.sh"]
    assert (repo / "scripts" / "deploy.sh").read_text() == "echo mine\n"
    assert (repo / "CLAUDE.md").read_text().startswith("# my project\n")
    # the engine now lives under .fulcrumaxe/engine, the old copy is gone
    assert (repo / ENGINE / "fx_engine" / "server.py").is_file()
    for old in ("fx_engine", "hooks", "templates", ".claude/agents/executor.md"):
        assert not (repo / old).exists(), old
    assert (repo / ".claude" / "agents" / "fx-executor.md").is_file()
    # report names the file left in place and says how to undo
    rep = (repo / ENGINE / "migration-report.md").read_text()
    assert "scripts/coldstart.sh" in rep and "git restore" in rep
    assert "no fleet database on this host" in rep and "not visible to this check" in rep
    assert "unused by the engine" in rep       # what a kept, edited engine file means
    # hooks point at the engine dir, once each; legacy CLAUDE.md block replaced
    settings = (repo / ".claude" / "settings.json").read_text()
    assert "CLAUDE_PROJECT_DIR/hooks/" not in settings and "CLAUDE_PROJECT_DIR/scripts/" not in settings
    sandbox = [(g.get("matcher"), h["command"]) for g in json.loads(settings)["hooks"]["PreToolUse"]
               for h in g["hooks"] if "hooks/sandbox.py" in h["command"]]
    matchers = [m for m, _ in sandbox]
    assert len(matchers) == len(set(matchers)) and {"Bash", "Edit", "Write"} <= set(matchers)
    assert all(".fulcrumaxe/engine/hooks/sandbox.py" in c for _, c in sandbox)
    claude = (repo / "CLAUDE.md").read_text()
    assert "LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START" not in claude and "FULCRUMAXE:BEGIN v2" in claude
    # moved files are no longer in the ownership manifest
    man = json.loads((repo / ".autonomous-team" / "engine-files.json").read_text())
    assert not any(f["path"].startswith("hooks/") for f in man["files"])
    assert not (repo / ".autonomous-team" / "migration-trash").exists()


def test_shims_forward_and_only_for_unedited_files(migrated, tmp_path):
    repo, _, _ = migrated
    shims = json.loads((repo / ENGINE / "legacy-shims.json").read_text())["shims"]
    names = {s["path"] for s in shims}
    assert "scripts/start-the-day.sh" in names and "scripts/coldstart.sh" not in names
    target = repo / ENGINE / "scripts" / "merge-and-hook.sh"
    probe = tmp_path / "probe"          # never inside the module-scoped repo
    shutil.copy(target, probe)
    target.write_text('echo "ran with $*"\n')
    try:
        r = subprocess.run(["bash", str(repo / "scripts" / "merge-and-hook.sh"), "--pr", "7"], capture_output=True, text=True)
    finally:
        shutil.copy(probe, target)
    assert r.returncode == 0 and "ran with --pr 7" in r.stdout and "deprecated" in r.stderr
    assert not (repo / "probe").exists()


def test_second_run_is_a_no_op(migrated, env):
    repo, _, _ = migrated
    before = snap(repo)
    stamp_before = (repo / ".autonomous-team" / "engine-install.json").read_bytes()
    r = boot(repo, env, "--migrate-layout")
    assert r.returncode == 0 and "already layout 2" in r.stdout
    assert snap(repo) == before
    assert (repo / ".autonomous-team" / "engine-install.json").read_bytes() == stamp_before


def test_fresh_layout2_install_is_a_no_op(tmp_path, env):
    repo = tmp_path / "repo"
    fresh_repo(repo)
    assert boot(repo, env).returncode == 0
    before = snap(repo)
    r = boot(repo, env, "--migrate-layout")
    assert r.returncode == 0 and "already layout 2" in r.stdout
    assert snap(repo) == before


def test_refuses_while_a_run_is_live(work, env, tmp_path):
    (work / ".autonomous-team" / "worktrees.json").write_text(json.dumps(
        [{"id": "agent-1", "role": "executor", "status": "active", "pid": os.getpid()}]))
    before = snap(work)
    r = boot(work, env, "--migrate-layout")
    assert r.returncode == 12 and "run is live" in r.stdout
    assert snap(work) == before and stamp(work) == 1 and not (work / ".fulcrumaxe").exists()
    # a dead pid, or a finished entry, is not live
    (work / ".autonomous-team" / "worktrees.json").write_text(json.dumps(
        [{"id": "a", "role": "executor", "status": "merged", "pid": os.getpid()}]))
    assert subprocess.run(["python3", str(ROOT / "loop-bootstrap" / "migrate_layout.py"), "plan", str(work), str(ROOT),
                           SLUG, str(tmp_path / "plan.json")], env=env, capture_output=True).returncode == 0


def test_refuses_on_a_live_fleet_agent(work, env):
    fleet = Path(env["AUTONOMOUS_FLEET_STATE_DIR"])
    fleet.mkdir(exist_ok=True)
    con = sqlite3.connect(fleet / "fleet.db")
    con.execute("CREATE TABLE agents (project_name TEXT, agent_id TEXT, role TEXT, started_at TEXT, pid INTEGER)")
    con.execute("INSERT INTO agents VALUES ('widget','a1','executor','now',?)", (os.getpid(),))
    con.commit()
    con.close()
    (work / ".autonomous-team" / "project.json").write_text("{}")
    (work / ".autonomous-team" / "config.json").write_text(json.dumps({"project_name": "widget"}))
    try:
        r = boot(work, env, "--migrate-layout")
        assert r.returncode == 12 and "fleet agent a1" in r.stdout and stamp(work) == 1
    finally:
        (fleet / "fleet.db").unlink()


def test_symlinked_engine_dir_is_refused_and_never_followed(work, env, tmp_path):
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "sandbox.py").write_text("precious\n")
    shutil.rmtree(work / "hooks")
    os.symlink(outside, work / "hooks")
    before, out_before = snap(work), snap(outside)
    r = boot(work, env, "--migrate-layout")
    assert r.returncode != 0
    assert snap(work) == before and snap(outside) == out_before and stamp(work) == 1
    assert not (work / ".fulcrumaxe").exists()


def test_link_leaving_the_repo_is_refused(work, env, tmp_path):
    secret = tmp_path / "secret.txt"
    secret.write_text("secret\n")
    (work / "scripts" / "start-the-day.sh").unlink()
    os.symlink(secret, work / "scripts" / "start-the-day.sh")
    before = snap(work)
    r = boot(work, env, "--migrate-layout")
    assert r.returncode != 0 and secret.read_text() == "secret\n"
    assert snap(work) == before and stamp(work) == 1


def test_link_inside_the_repo_is_left_alone(work, env):
    link = work / "scripts" / "merge-and-hook.sh"
    link.unlink()
    os.symlink("deploy.sh", link)
    r = boot(work, env, "--migrate-layout")
    assert r.returncode == 0, r.stdout + r.stderr
    assert link.is_symlink() and os.readlink(link) == "deploy.sh"
    assert (work / "scripts" / "deploy.sh").read_text() == "echo mine\n"
    assert "scripts/merge-and-hook.sh" in (work / ENGINE / "migration-report.md").read_text()


def test_interrupted_move_then_rerun_matches_an_uninterrupted_one(l1, env, tmp_path, migrated):
    repo = tmp_path / "repo"
    shutil.copytree(l1, repo, symlinks=True)
    with open(repo / "scripts" / "coldstart.sh", "a") as f:
        f.write("# my local edit\n")
    git(repo, "commit", "-qam", "edit")
    r = boot(repo, env, "--migrate-layout", extra={"FX_MIGRATE_KILL_AFTER": "40"})
    assert r.returncode == 137
    assert stamp(repo) == 1 and (repo / ".autonomous-team" / "migration-trash" / "journal.jsonl").is_file()
    r = boot(repo, env, "--migrate-layout")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "interrupted earlier migration was undone" in r.stdout
    assert stamp(repo) == 2 and not (repo / ".autonomous-team" / "migration-trash").exists()
    done, _, _ = migrated
    a, b = snap(repo), snap(done)
    # the report's counts differ (the first, killed run had already rewritten the hooks)
    assert ".fulcrumaxe/engine/migration-report.md" in a
    for d in (a, b):
        d.pop(".autonomous-team/engine-files.json", None)
        d.pop(".fulcrumaxe/engine/migration-report.md", None)
    # per-clone memory directory names differ with the path; everything else is identical
    a = {k: v for k, v in a.items() if not k.startswith(".claude/projects/")}
    b = {k: v for k, v in b.items() if not k.startswith(".claude/projects/")}
    # the folder of saved originals is named after the run that saved them
    named = [{re.sub(r"(adopted-originals/)[^/]+", r"\1RUN", k): v for k, v in d.items()} for d in (a, b)]
    assert len(named[0]) == len(a) and named[0] == named[1]


def test_failure_part_way_leaves_a_working_layout1_install(work, env):
    # an old recorded build the engine cannot vouch for: the record must survive a failure unchanged
    rec = work / ".autonomous-team" / "engine-install.json"
    d = json.loads(rec.read_text())
    d["engine_commit"] = "a" * 40
    rec.write_text(json.dumps(d, indent=2) + "\n")
    git(work, "commit", "-qam", "old build")
    rec_before = rec.read_bytes()
    before = {k: v for k, v in snap(work).items()}
    r = boot(work, env, "--migrate-layout", extra={"FX_MIGRATE_FAIL_AFTER": "25"})
    assert r.returncode != 0 and "still layout 1" in r.stdout
    after = snap(work)
    assert stamp(work) == 1
    assert rec.read_bytes() == rec_before           # stamp, engine_commit and clock all untouched
    # every file the layout 1 install had is back, byte for byte
    assert {k: v for k, v in after.items() if k in before and not k.startswith(".claude/settings")
            and k not in ("CLAUDE.md", ".autonomous-team/engine-files.json")} == \
        {k: v for k, v in before.items() if not k.startswith(".claude/settings")
         and k not in ("CLAUDE.md", ".autonomous-team/engine-files.json")}
    assert not (work / ".autonomous-team" / "migration-trash").exists()
    assert "CLAUDE_PROJECT_DIR/hooks/sandbox.py" in (work / ".claude" / "settings.json").read_text() or \
        ".fulcrumaxe/engine/hooks/sandbox.py" in (work / ".claude" / "settings.json").read_text()
    assert (work / "hooks" / "sandbox.py").is_file() and (work / "scripts" / "start-the-day.sh").is_file()
    # the retry still has the old record, finishes, and only then adopts the new commit
    r = boot(work, env, "--migrate-layout")
    assert r.returncode == 0, r.stdout + r.stderr
    done = json.loads(rec.read_text())
    assert done["layout"] == 2 and done["engine_commit"] != "a" * 40


def test_update_apply_previews_then_migrates(work, env):
    ua = work / "scripts" / "update-apply.sh"
    shutil.copy(UPDATE_APPLY_SRC, ua)
    cmd = ["bash", str(ua), "--engine-root", str(ROOT), "--repo", SLUG, "--migrate-layout"]
    before = snap(work)
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=work)
    assert r.returncode == 10, r.stdout + r.stderr
    after = snap(work)
    after.pop(".autonomous-team/migrate-preview.json")
    assert after == before and stamp(work) == 1 and not (work / ".fulcrumaxe").exists()
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=work)
    assert r.returncode == 0, r.stdout + r.stderr
    assert stamp(work) == 2 and not (work / ".autonomous-team" / "migrate-preview.json").exists()
    # on layout 2 the same command says so and writes nothing
    done = snap(work)
    r = subprocess.run(["bash", str(work / ENGINE / "scripts" / "update-apply.sh"), "--migrate-layout"], env=env,
                       capture_output=True, text=True, cwd=work)
    assert r.returncode == 0 and "already layout 2" in r.stdout and snap(work) == done


# --- in-process checks of the hostile-input paths (no bootstrap run) ------------
import sys  # noqa: E402

sys.path.insert(0, str(ROOT / "loop-bootstrap"))
import migrate_layout as ml  # noqa: E402

TRASH = ".autonomous-team/migration-trash"


def _journal(repo, *entries):
    d = repo / TRASH
    d.mkdir(parents=True, exist_ok=True)
    (d / "journal.jsonl").write_text("".join(json.dumps(e) + "\n" for e in entries))


def _mini(tmp_path):
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / ".autonomous-team").mkdir()
    return repo


def test_hostile_journal_slot_outside_the_repo_is_refused(tmp_path):
    repo = _mini(tmp_path)
    victim = tmp_path / "victim"
    victim.write_text("outside\n")
    _journal(repo, {"rel": "scripts/pwn.sh", "slot": "../victim"},
             {"rel": "scripts/pwn2.sh", "slot": TRASH + "/../../../victim"})
    ml.recover(repo)
    assert victim.read_text() == "outside\n"
    assert not (repo / "scripts" / "pwn.sh").exists() and not (repo / "scripts" / "pwn2.sh").exists()


def test_hostile_journal_rel_outside_the_repo_is_refused(tmp_path):
    repo = _mini(tmp_path)
    (repo / TRASH).mkdir(parents=True)
    (repo / TRASH / "00000").write_text("planted\n")
    (repo / TRASH / "00001").write_text("planted\n")
    _journal(repo, {"rel": "../created", "slot": TRASH + "/00000"},
             {"rel": str(tmp_path / "abs"), "slot": TRASH + "/00001"},
             {"rel": "CLAUDE.md", "slot": TRASH + "/00001"},       # not an engine payload path
             {"rel": "scripts/../../up", "slot": TRASH + "/00000"})
    ml.recover(repo)
    assert not (tmp_path / "created").exists() and not (tmp_path / "abs").exists() and not (tmp_path / "up").exists()
    assert not (repo / "CLAUDE.md").exists()


def test_a_well_formed_journal_entry_is_still_put_back(tmp_path):
    repo = _mini(tmp_path)
    (repo / TRASH).mkdir(parents=True)
    (repo / TRASH / "00000").write_text("echo hi\n")
    _journal(repo, {"rel": "scripts/x.sh", "slot": TRASH + "/00000"})
    ml.recover(repo)
    assert (repo / "scripts" / "x.sh").read_text() == "echo hi\n"


@pytest.mark.parametrize("bad", ["../x", "a/../b", "/abs", "a//b", "a/./b", ""])
def test_path_helpers_reject_escapes(tmp_path, bad):
    repo = _mini(tmp_path)
    for fn in (ml.kind, ml.read, ml.unlink):
        with pytest.raises(ml.Unsafe):
            fn(str(repo), bad)
    with pytest.raises(ml.Unsafe):
        ml.rename(str(repo), bad, "scripts/y")


def test_preview_does_not_act_on_a_pending_journal(work, env):
    (work / TRASH).mkdir(parents=True)
    (work / TRASH / "00000").write_text("kept in trash\n")
    (work / "scripts" / "gone.sh").unlink(missing_ok=True)
    _journal(work, {"rel": "scripts/gone.sh", "slot": TRASH + "/00000"})
    r = boot(work, env, "--migrate-layout", "--dry-run")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "interrupted earlier migration is pending" in r.stdout
    assert (work / TRASH / "00000").is_file() and not (work / "scripts" / "gone.sh").exists()
    assert stamp(work) == 1 and not (work / ".fulcrumaxe").exists()


def test_hook_rewrite_replaces_whole_path_tokens_only(tmp_path):
    repo = _mini(tmp_path)
    (repo / ".claude").mkdir()
    cmd = lambda p: {"hooks": [{"type": "command", "command": 'bash "$CLAUDE_PROJECT_DIR/%s"' % p}]}  # noqa: E731
    (repo / ".claude" / "settings.json").write_text(json.dumps(
        {"hooks": {"Stop": [cmd("scripts/x.sh"), cmd("scripts/x.sh.local"), cmd("scripts/x.sh/../y"), cmd("my-scripts/x.sh")]}}))
    (parsed, n) = ml.rewrite_hooks(str(repo), ["scripts/x.sh"])
    got = [g["hooks"][0]["command"] for g in parsed[1]["hooks"]["Stop"]]
    assert got[0] == 'bash "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine/scripts/x.sh"'
    assert got[1] == 'bash "$CLAUDE_PROJECT_DIR/scripts/x.sh.local"'
    assert got[3] == 'bash "$CLAUDE_PROJECT_DIR/my-scripts/x.sh"'
    assert n == 1


def test_recorded_commit_is_trusted_only_when_on_the_engine_main(tmp_path):
    eng = tmp_path / "eng"
    eng.mkdir()
    run = lambda *a: subprocess.run(["git", "-C", str(eng), "-c", "user.name=t", "-c", "user.email=t@t", *a],  # noqa: E731
                                    check=True, capture_output=True, text=True).stdout.strip()
    run("init", "-q", "-b", "main")
    (eng / "f").write_text("1")
    run("add", "f")
    run("commit", "-qm", "one")
    on_main = run("rev-parse", "HEAD")
    run("checkout", "-q", "-b", "side")
    (eng / "f").write_text("2")
    run("commit", "-qam", "two")
    off_main = run("rev-parse", "HEAD")
    assert ml._trusted_commit(str(eng), on_main)
    assert not ml._trusted_commit(str(eng), off_main)
    for bad in (None, "", "main", on_main[:12], "0" * 40, on_main.upper(), "--output=x"):
        assert not ml._trusted_commit(str(eng), bad)


def test_live_check_notes_a_missing_fleet_database_and_finish_rechecks(tmp_path, monkeypatch):
    repo = _mini(tmp_path)
    monkeypatch.setenv("AUTONOMOUS_FLEET_STATE_DIR", str(tmp_path / "nofleet"))
    found, notes = ml.live_runs(str(repo))
    assert not found and any("no fleet database on this host" in n for n in notes)
    (repo / ".autonomous-team" / "worktrees.json").write_text(json.dumps(
        [{"id": "w", "role": "executor", "status": "active", "pid": os.getpid()}]))
    plan = tmp_path / "plan.json"
    plan.write_text(json.dumps({"move": [], "keep": [], "shims": [], "legacy_block_sha": ""}))
    before = snap(repo)
    assert ml.cmd_finish(str(repo), str(plan)) == ml.EXIT_LIVE       # a run started after the plan
    assert snap(repo) == before


def test_journal_slot_must_be_a_numbered_trash_slot(tmp_path, capsys):
    repo = _mini(tmp_path)
    (repo / ".git").mkdir()
    (repo / ".git" / "config").write_text("[core]\n")
    (repo / "CLAUDE.md").write_text("mine\n")
    _journal(repo, {"rel": "scripts/a.sh", "slot": ".git/config"},
             {"rel": "scripts/b.sh", "slot": "CLAUDE.md"})
    ml.recover(repo)
    assert (repo / ".git" / "config").read_text() == "[core]\n" and (repo / "CLAUDE.md").read_text() == "mine\n"
    assert not (repo / "scripts" / "a.sh").exists() and not (repo / "scripts" / "b.sh").exists()
    assert "2 journal line(s) ignored" in capsys.readouterr().out


def test_journal_slot_with_a_trailing_newline_is_refused(tmp_path, capsys):
    repo = _mini(tmp_path)
    (repo / TRASH).mkdir(parents=True)
    (repo / TRASH / "00000\n").write_text("planted\n")
    _journal(repo, {"rel": "scripts/c.sh", "slot": TRASH + "/00000\n"})
    ml.recover(repo)
    assert not (repo / "scripts" / "c.sh").exists()
    assert "1 journal line(s) ignored" in capsys.readouterr().out


def test_a_pid_that_is_not_a_number_is_a_clean_refusal(tmp_path, monkeypatch):
    repo = _mini(tmp_path)
    fleet = tmp_path / "fleet"
    fleet.mkdir()
    con = sqlite3.connect(fleet / "fleet.db")
    con.execute("CREATE TABLE agents (project_name TEXT, agent_id TEXT, role TEXT, started_at TEXT, pid)")
    con.execute("INSERT INTO agents VALUES ('repo','a1','executor','now','not-a-pid')")
    con.commit()
    con.close()
    monkeypatch.setenv("AUTONOMOUS_FLEET_STATE_DIR", str(fleet))
    with pytest.raises(ml.Unsafe):
        ml.live_runs(str(repo))
