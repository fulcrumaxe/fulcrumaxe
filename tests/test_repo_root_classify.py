"""The REPO_ROOT classification table is deterministic and matches the tree."""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GEN = ROOT / "scripts" / "ci" / "repo-root-classify.py"


def run(*args, cwd=ROOT):
    return subprocess.run([sys.executable, str(GEN), *args], cwd=cwd,
                          capture_output=True, text=True)


def test_output_is_deterministic():
    a, b = run("--print"), run("--print")
    assert a.returncode == 0 and a.stdout == b.stdout


def test_committed_table_matches_tree():
    r = run("--check")
    assert r.returncode == 0, r.stderr


def test_every_use_has_exactly_one_known_class():
    r = run("--list")
    assert r.returncode == 0
    lines = r.stdout.splitlines()
    assert lines
    for line in lines:
        assert line.split(":", 3)[2] in {"engine", "project", "unclear"}, line


def _repo(tmp_path):
    def git(*a):
        subprocess.run(["git", "-C", str(tmp_path), *a], check=True,
                       capture_output=True)
    git("init", "-q")
    git("config", "user.email", "t@example.com")
    git("config", "user.name", "t")
    (tmp_path / "scripts").mkdir()
    (tmp_path / "scripts" / "a.sh").write_text('x="$REPO_ROOT/fx_engine/y.py"\n')
    git("add", "-A")
    return git


def test_new_use_without_table_update_fails(tmp_path):
    git = _repo(tmp_path)
    assert run("--write", "--root", str(tmp_path)).returncode == 0
    assert run("--check", "--root", str(tmp_path)).returncode == 0
    (tmp_path / "scripts" / "b.sh").write_text('y="$REPO_ROOT/CLAUDE.md"\n')
    git("add", "-A")
    r = run("--check", "--root", str(tmp_path))
    assert r.returncode == 1 and "stale" in r.stderr


def test_classes_follow_the_rules(tmp_path):
    _repo(tmp_path)
    (tmp_path / "scripts" / "c.sh").write_text(
        'a="$REPO_ROOT/CLAUDE.md"\nb="$REPO_ROOT/zzz"\n'
        'REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"\n'
        'REPO_ROOT="$(git rev-parse --show-toplevel)"\n')
    subprocess.run(["git", "-C", str(tmp_path), "add", "-A"], check=True)
    got = [ln.split(":", 3)[2] for ln in run("--list", "--root", str(tmp_path)).stdout.splitlines()
           if ln.startswith("scripts/c.sh")]
    assert got == ["project", "unclear", "engine", "project"]
