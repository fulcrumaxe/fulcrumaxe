"""fx_engine/fx_paths.py and scripts/lib/fx-paths.sh must resolve identically.

Both halves run against the same fixture repos (tests/fixtures/fx_paths_*): the
case table gives one expected answer per case, and each half is checked against
it, so agreement is proven rather than assumed. tests/test_fx_paths.sh does the
same from the shell side.
"""
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
FIX = ROOT / "tests" / "fixtures"
SH_LIB = ROOT / "scripts" / "lib" / "fx-paths.sh"
sys.path.insert(0, str(ROOT / "fx_engine"))
import fx_paths  # noqa: E402

PY_PROBE = (
    "import sys, os; sys.path.insert(0, sys.argv[1]); import fx_paths\n"
    "try:\n"
    "    eng = fx_paths.engine_dir()\n"
    "except fx_paths.FxPathsError:\n"
    "    sys.stdout.buffer.write(b'ERR\\n'); sys.exit(0)\n"
    "try:\n"
    "    lay = fx_paths.layout()\n"
    "except fx_paths.FxPathsError:\n"
    "    lay = None\n"
    "root = fx_paths.project_root()\n"
    "try:\n"
    "    fx_paths.require_project_root(); req = ''\n"
    "except fx_paths.FxPathsError:\n"
    "    req = ' REQ_ERR'\n"
    "line = ' '.join([str(lay) if lay else '-', root or '-', eng]) + req\n"
    "sys.stdout.buffer.write(os.fsencode(line) + b'\\n')\n"
)
SH_PROBE = (
    'source "$1" 2>/dev/null || { echo ERR; exit 0; }\n'
    'fx_require_project_root 2>/dev/null && req="" || req=" REQ_ERR"\n'
    'echo "${FX_LAYOUT:--} ${FX_PROJECT_ROOT:--} $FX_ENGINE_DIR$req"\n'
)


def _sub(text):
    """Table placeholders: @SP is a space, @FF the non-UTF-8 byte 0xff."""
    return text.replace("@SP", " ").replace("@FF", os.fsdecode(b"\xff"))


def _cases():
    rows = []
    for line in (FIX / "fx_paths_cases.tsv").read_text().splitlines():
        name, cwd, env, lib, expect = line.split("\t")
        rows.append((name, cwd, env, lib, expect))
    return rows


@pytest.fixture(scope="module")
def fixtures(tmp_path_factory):
    d = tmp_path_factory.mktemp("fxp").resolve()
    subprocess.run(["bash", str(FIX / "fx_paths_fixtures.sh"), str(d)], check=True)
    return d


def _env(d, env_field):
    env = {k: v for k, v in os.environ.items() if not k.startswith("FX_")}
    env["GIT_CEILING_DIRECTORIES"] = str(d)
    if env_field != "-":
        for tok in env_field.replace("@D", str(d)).split():
            k, _, v = tok.partition("=")
            env[k] = v
        # a bare "KEY=" token must reach the process as an empty value
    return env


def _expected(d, expect):
    if expect == "ERR":
        return "ERR"
    layout, root, engine, *q = expect.split()
    root = "-" if root == "-" else str(d / _sub(root))
    engine = str(ROOT) if engine == "@E" else str(d / _sub(engine))
    return f"{layout} {root} {engine}" + (" " + q[0] if q else "")


@pytest.mark.parametrize("name,cwd,env,lib,expect", _cases(), ids=[c[0] for c in _cases()])
def test_both_halves_match_table(fixtures, name, cwd, env, lib, expect):
    want = _expected(fixtures, expect)
    envd = _env(fixtures, env)
    cwdp = fixtures / _sub(cwd)
    eng = fixtures / "l2" / ".fulcrumaxe" / "engine"
    libs = {
        "real": (SH_LIB, ROOT / "fx_engine"),
        "link": (fixtures / "l2" / "tools" / "fx-paths.sh", eng / "fx_engine"),
        "l2": (eng / "scripts" / "lib" / "fx-paths.sh", eng / "fx_engine"),
        "l2link": (fixtures / "l2link_target" / "scripts" / "lib" / "fx-paths.sh",
                   fixtures / "l2link_target" / "fx_engine"),
    }
    libp, pyp = libs[lib]
    py = os.fsdecode(subprocess.run([sys.executable, "-I", "-c", PY_PROBE, str(pyp)],
                                    cwd=cwdp, env=envd, capture_output=True).stdout).rstrip("\n")
    sh = os.fsdecode(subprocess.run(["bash", "-c", SH_PROBE, "x", str(libp)],
                                    cwd=cwdp, env=envd, capture_output=True).stdout).rstrip("\n")
    assert py == want, f"python half: {py!r} != {want!r}"
    assert sh == want, f"shell half: {sh!r} != {want!r}"


def test_shell_source_failure_exports_nothing_and_says_why(fixtures):
    r = subprocess.run(["bash", "-c", 'source "$1"; echo "rc=$? [${FX_LAYOUT-}]"', "x", str(SH_LIB)],
                       cwd=fixtures / "l1", env=_env(fixtures, "FX_ENGINE_DIR=@D/nope"), capture_output=True, text=True)
    assert "rc=1 []" in r.stdout
    assert "FX_ENGINE_DIR is not a directory" in r.stderr


def test_shell_require_reports_the_recorded_error(fixtures):
    r = subprocess.run(["bash", "-c", 'source "$1" && fx_require_project_root; echo "rc=$? [${FX_LAYOUT-}]"', "x", str(SH_LIB)],
                       cwd=fixtures / "l2miss", env=_env(fixtures, "-"), capture_output=True, text=True)
    assert "rc=1 []" in r.stdout
    assert "engine directory is missing" in r.stderr


def test_shell_does_not_touch_shell_options(fixtures):
    r = subprocess.run(["bash", "-c", 'before=$-; source "$1"; [ "$before" = "$-" ] && echo same', "x", str(SH_LIB)],
                       cwd=fixtures / "l1", env=_env(fixtures, "-"), capture_output=True, text=True)
    assert r.stdout.strip() == "same"


# --- in-process behaviour of the Python half -------------------------------

@pytest.fixture
def inproc(fixtures, monkeypatch):
    for k in list(os.environ):
        if k.startswith("FX_"):
            monkeypatch.delenv(k)
    monkeypatch.setenv("GIT_CEILING_DIRECTORIES", str(fixtures))
    fx_paths._reset_for_tests()
    yield fixtures
    fx_paths._reset_for_tests()


def test_layout1_engine_dir_is_the_library_tree_from_any_cwd(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "l1" / "sub")  # a different git repo
    assert fx_paths.layout() == 1
    assert fx_paths.project_root() == str(inproc / "l1")
    assert fx_paths.engine_dir() == str(ROOT)
    fx_paths._reset_for_tests()
    monkeypatch.chdir(inproc / "nogit")
    assert fx_paths.engine_dir() == str(ROOT)


def test_no_root_is_not_an_error_until_required(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "nogit")
    assert fx_paths.project_root() is None
    assert fx_paths.layout() is None
    with pytest.raises(fx_paths.FxPathsError, match="not inside a git repository"):
        fx_paths.require_project_root()
    fx_paths._reset_for_tests()
    monkeypatch.chdir(inproc / "l1")
    assert fx_paths.require_project_root() == str(inproc / "l1")


def test_layout2_engine_is_the_library_tree(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "l2")
    monkeypatch.setattr(fx_paths, "_LIB_ENGINE", str(inproc / "l2" / ".fulcrumaxe" / "engine"))
    assert fx_paths.layout() == 2
    assert fx_paths.engine_dir() == str(inproc / "l2" / ".fulcrumaxe" / "engine")


def test_layout2_with_a_different_engine_is_a_project_side_error(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "l2")  # the real library tree is not l2's engine dir
    assert fx_paths.engine_dir() == str(ROOT)  # engine-only callers are unaffected
    assert fx_paths.project_root() is None
    with pytest.raises(fx_paths.FxPathsError, match="not "):
        fx_paths.require_project_root()
    with pytest.raises(fx_paths.FxPathsError, match="not "):
        fx_paths.layout()


def test_bad_json_does_not_stop_engine_only_use(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "malformed")
    assert fx_paths.engine_dir() == str(ROOT)
    with pytest.raises(fx_paths.FxPathsError):
        fx_paths.require_project_root()


def test_broken_layout2_does_not_stop_engine_only_use(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "l2miss")
    assert fx_paths.engine_dir() == str(ROOT)
    with pytest.raises(fx_paths.FxPathsError, match="missing"):
        fx_paths.require_project_root()


def test_bad_engine_dir_env_is_fatal(inproc, monkeypatch):
    monkeypatch.setenv("FX_ENGINE_DIR", str(inproc / "nope"))
    monkeypatch.chdir(inproc / "l1")
    with pytest.raises(fx_paths.FxPathsError, match="FX_ENGINE_DIR"):
        fx_paths.engine_dir()


def test_error_is_fx_paths_error(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "malformed")
    with pytest.raises(fx_paths.FxPathsError):
        fx_paths.layout()


def test_cached_per_process_until_reset(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "l1")
    assert fx_paths.project_root() == str(inproc / "l1")
    monkeypatch.chdir(inproc / "l1x")
    assert fx_paths.project_root() == str(inproc / "l1")  # cached
    fx_paths._reset_for_tests()
    assert fx_paths.project_root() == str(inproc / "l1x")


def test_errors_are_not_cached(inproc, monkeypatch):
    monkeypatch.chdir(inproc / "malformed")
    with pytest.raises(fx_paths.FxPathsError):
        fx_paths.layout()
    monkeypatch.chdir(inproc / "l1")
    assert fx_paths.layout() == 1


def test_public_surface_is_four_functions():
    public = {n for n in dir(fx_paths) if not n.startswith("_") and callable(getattr(fx_paths, n))
              and getattr(getattr(fx_paths, n), "__module__", "") == "fx_paths"}
    assert public == {"layout", "project_root", "engine_dir", "require_project_root", "FxPathsError"}


def test_undecodable_git_output_is_fx_paths_error(inproc, monkeypatch):
    # Where the filesystem cannot make a path the codec rejects, drive the
    # decode step directly: any decode failure must surface as FxPathsError.
    monkeypatch.chdir(inproc / "l1")

    def boom(_raw):
        raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")

    monkeypatch.setattr(fx_paths.os, "fsdecode", boom)
    with pytest.raises(fx_paths.FxPathsError):
        fx_paths.require_project_root()
