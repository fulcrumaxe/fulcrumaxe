"""tests/backend/test_app_manifest.py

The vendored cloud app manifest schema: stamp and sync check (including the pinned fixture set, symlink refusal
and atomic sync), and verdict parity with the cloud's conformance fixtures (valid ones accepted, invalid ones
rejected). The zod-only fixtures hold cross-field rules a JSON Schema cannot express; they are listed in
CROSS_FIELD_EXCEPTIONS with the reason. All offline.
"""
from __future__ import annotations

import importlib.util
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))

from fx_engine import app_manifest as am  # noqa: E402

VENDOR = ROOT / "schemas" / "app-manifest"
SHA = "a" * 40


def _load_sync():
    spec = importlib.util.spec_from_file_location("sync_app_manifest", ROOT / "scripts" / "sync-app-manifest.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _fixtures(kind: str) -> list[Path]:
    return sorted((VENDOR / "fixtures" / kind).glob("*.json"))


@pytest.fixture
def vend(tmp_path, monkeypatch):
    """The sync module pointed at a scratch copy of the vendored tree."""
    sync = _load_sync()
    vendor = tmp_path / "schemas" / "app-manifest"
    shutil.copytree(VENDOR, vendor)
    monkeypatch.setattr(sync, "VENDOR", vendor)
    monkeypatch.setattr(sync, "SCHEMA", vendor / "app-manifest.schema.json")
    monkeypatch.setattr(sync, "STAMP", vendor / "app-manifest.schema.stamp")
    monkeypatch.setattr(sync, "FIXTURES", vendor / "fixtures")
    return sync


def _fake_cloud(tmp_path: Path) -> Path:
    cloud = tmp_path / "cloud"
    src = cloud / "packages" / "app-manifest"
    shutil.copytree(VENDOR / "fixtures", src / "fixtures")
    shutil.copyfile(VENDOR / "app-manifest.schema.json", src / "app-manifest.schema.json")
    return cloud


def _tree(root: Path) -> dict:
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()}


def _cli(*args):
    return subprocess.run(
        [sys.executable, str(ROOT / "scripts" / "sync-app-manifest.py"), *args], capture_output=True, text=True
    )


# --- stamp and offline check -------------------------------------------------------------------------------------


def test_stamp_matches_vendored_files():
    assert _load_sync().check(None) == []


def test_stamp_records_source_and_every_fixture():
    stamp = json.loads((VENDOR / "app-manifest.schema.stamp").read_text())
    assert len(stamp["sha256"]) == 64
    assert stamp["source"]["repo"] == "fulcrumaxe/fulcrumaxe-cloud"
    assert stamp["source"]["path"] == "packages/app-manifest/app-manifest.schema.json"
    assert len(stamp["source"]["commit"]) == 40
    on_disk = {f"{k}/{f.name}" for k in ("valid", "invalid", "zod-only") for f in _fixtures(k)}
    assert set(stamp["fixtures"]) == on_disk


def test_check_fails_when_schema_bytes_change(vend):
    (vend.VENDOR / "app-manifest.schema.json").write_text('{"edited": true}\n')
    errs = vend.check(None)
    assert errs and "stamp" in errs[0]


@pytest.mark.parametrize("kind", ["valid", "invalid"])
def test_stray_fixture_fails_offline(vend, kind):
    # A well-behaved extra fixture must still be caught: the stamp pins the set of files.
    src = next((vend.FIXTURES / kind).glob("*.json"))
    (vend.FIXTURES / kind / "stray.json").write_bytes(src.read_bytes())
    assert any(f"not in the stamp: {kind}/stray.json" in e for e in vend.check(None))


def test_removed_fixture_fails_offline(vend):
    next((vend.FIXTURES / "valid").glob("*.json")).unlink()
    assert any("missing" in e for e in vend.check(None))


def test_edited_fixture_fails_offline(vend):
    f = next((vend.FIXTURES / "invalid").glob("*.json"))
    f.write_text(f.read_text() + " ")
    assert any("differ from the stamp" in e for e in vend.check(None))


def test_check_against_cloud_passes_when_identical(vend, tmp_path):
    assert vend.check(_fake_cloud(tmp_path)) == []


def test_check_against_cloud_fails_when_schema_differs(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    p = cloud / "packages" / "app-manifest" / "app-manifest.schema.json"
    p.write_text(p.read_text() + "\n")
    assert any("differs from the cloud" in e for e in vend.check(cloud))


def test_check_against_cloud_fails_when_a_fixture_differs(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    (cloud / "packages" / "app-manifest" / "fixtures" / "valid" / "extra.json").write_text("{}")
    assert any("fixtures differ" in e for e in vend.check(cloud))


# --- sync: symlinks, non-json, atomicity ------------------------------------------------------------------------------


def test_sync_copies_and_stamps(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    shutil.rmtree(vend.FIXTURES)
    vend.sync(cloud, SHA)
    assert vend.check(cloud) == []
    assert json.loads(vend.STAMP.read_text())["source"]["commit"] == SHA


def test_sync_ignores_non_json_files(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    (cloud / "packages" / "app-manifest" / "fixtures" / "valid" / "notes.txt").write_text("x")
    vend.sync(cloud, SHA)
    assert not (vend.FIXTURES / "valid" / "notes.txt").exists()
    assert vend.check(cloud) == []


def test_sync_refuses_symlinked_schema_and_changes_nothing(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    schema = cloud / "packages" / "app-manifest" / "app-manifest.schema.json"
    outside = tmp_path / "outside.json"
    outside.write_text('{"secret": 1}')
    schema.unlink()
    schema.symlink_to(outside)
    before = _tree(vend.VENDOR)
    with pytest.raises(vend.SyncError, match="symlink"):
        vend.sync(cloud, SHA)
    assert _tree(vend.VENDOR) == before


def test_sync_refuses_symlinked_fixture_and_changes_nothing(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    outside = tmp_path / "outside.json"
    outside.write_text("{}")
    (cloud / "packages" / "app-manifest" / "fixtures" / "valid" / "link.json").symlink_to(outside)
    before = _tree(vend.VENDOR)
    with pytest.raises(vend.SyncError, match="symlink"):
        vend.sync(cloud, SHA)
    assert _tree(vend.VENDOR) == before
    assert not [p for p in vend.VENDOR.parent.iterdir() if p.name.startswith(".app-manifest")]


def test_sync_refuses_symlinked_fixtures_dir(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    d = cloud / "packages" / "app-manifest" / "fixtures" / "invalid"
    moved = tmp_path / "moved-invalid"
    d.rename(moved)
    d.symlink_to(moved)
    with pytest.raises(vend.SyncError, match="symlink"):
        vend.sync(cloud, SHA)


def test_check_with_symlinked_cloud_schema_reports_an_error(vend, tmp_path):
    cloud = _fake_cloud(tmp_path)
    schema = cloud / "packages" / "app-manifest" / "app-manifest.schema.json"
    schema.unlink()
    schema.symlink_to(vend.SCHEMA)
    assert any("symlink" in e for e in vend.check(cloud))


def test_failed_sync_leaves_old_files(vend, tmp_path, monkeypatch):
    cloud = _fake_cloud(tmp_path)
    before = _tree(vend.VENDOR)
    real = vend.os.replace
    calls = []

    def flaky(a, b):
        calls.append(a)
        if len(calls) == 2:  # the swap-in of the new tree
            raise OSError("boom")
        return real(a, b)

    monkeypatch.setattr(vend.os, "replace", flaky)
    with pytest.raises(OSError):
        vend.sync(cloud, SHA)
    monkeypatch.undo()
    assert _tree(vend.VENDOR) == before


# --- inputs ----------------------------------------------------------------------------------------------------


@pytest.mark.parametrize("bad", ["not a sha; rm", "A" * 40, "a" * 39, "a" * 41, ""])
def test_sync_refuses_bad_commit(vend, tmp_path, bad):
    before = _tree(vend.VENDOR)
    with pytest.raises(vend.SyncError, match="40"):
        vend.sync(_fake_cloud(tmp_path), bad)
    assert _tree(vend.VENDOR) == before


def test_cli_missing_cloud_path_is_clean_exit_2(tmp_path):
    r = _cli("--cloud", str(tmp_path / "nope"), "--commit", SHA)
    assert r.returncode == 2 and "Traceback" not in r.stderr and "not a directory" in r.stderr


def test_cli_file_as_cloud_path_is_clean_exit_2(tmp_path):
    f = tmp_path / "file"
    f.write_text("x")
    r = _cli("--cloud", str(f), "--commit", SHA)
    assert r.returncode == 2 and "Traceback" not in r.stderr


def test_cli_check_with_missing_cloud_path_fails_cleanly(tmp_path):
    r = _cli("--check", "--cloud", str(tmp_path / "nope"))
    assert r.returncode == 1 and "Traceback" not in r.stderr and "not a directory" in r.stderr


def test_cli_bad_commit_exit_2(tmp_path):
    r = _cli("--cloud", str(_fake_cloud(tmp_path)), "--commit", "zzz")
    assert r.returncode == 2 and "Traceback" not in r.stderr


def test_cli_offline_check_ok():
    assert _cli("--check").returncode == 0


# --- parity with the cloud's conformance fixtures --------------------------------------------------------------------


def test_fixture_sets_are_present():
    assert len(_fixtures("valid")) >= 3
    assert len(_fixtures("invalid")) >= 15
    assert len(_fixtures("zod-only")) >= 1


@pytest.mark.parametrize("f", _fixtures("valid"), ids=lambda p: p.name)
def test_valid_fixture_accepted(f):
    assert am.manifest_errors(json.loads(f.read_text())) == []


@pytest.mark.parametrize("f", _fixtures("invalid"), ids=lambda p: p.name)
def test_invalid_fixture_rejected(f):
    assert am.manifest_errors(json.loads(f.read_text())) != []


def test_every_zod_only_fixture_is_a_documented_exception():
    names = {f.name for f in _fixtures("zod-only")}
    assert names == set(am.CROSS_FIELD_EXCEPTIONS)
    assert all(am.CROSS_FIELD_EXCEPTIONS[n] for n in names)


@pytest.mark.parametrize("f", _fixtures("zod-only"), ids=lambda p: p.name)
def test_zod_only_fixture_passes_the_schema_alone(f):
    # The cloud rejects these through code, not the schema; if this starts failing the exception list is stale.
    assert am.manifest_errors(json.loads(f.read_text())) == []


def test_error_text_names_the_field():
    errs = am.manifest_errors({"manifest_version": 1})
    assert errs and all(isinstance(e, str) for e in errs)
    assert any("name" in e for e in errs)
