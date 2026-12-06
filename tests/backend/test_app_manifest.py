"""tests/backend/test_app_manifest.py

The vendored cloud app manifest schema: stamp and sync check, and verdict parity with the cloud's conformance
fixtures (valid ones accepted, invalid ones rejected). The zod-only fixtures hold cross-field rules a JSON Schema
cannot express; they are listed in CROSS_FIELD_EXCEPTIONS with the reason. All offline.
"""
from __future__ import annotations

import importlib.util
import json
import shutil
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))

from backend import app_manifest as am  # noqa: E402

VENDOR = ROOT / "schemas" / "app-manifest"


def _load_sync():
    spec = importlib.util.spec_from_file_location("sync_app_manifest", ROOT / "scripts" / "sync-app-manifest.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _fixtures(kind: str) -> list[Path]:
    return sorted((VENDOR / "fixtures" / kind).glob("*.json"))


def test_stamp_matches_vendored_schema_bytes():
    sync = _load_sync()
    assert sync.check(None) == []


def test_stamp_records_source():
    stamp = json.loads((VENDOR / "app-manifest.schema.stamp").read_text())
    assert len(stamp["sha256"]) == 64
    assert stamp["source"]["repo"] == "fulcrumaxe/fulcrumaxe-cloud"
    assert stamp["source"]["path"] == "packages/app-manifest/app-manifest.schema.json"
    assert len(stamp["source"]["commit"]) == 40


def test_check_fails_when_schema_bytes_change(tmp_path, monkeypatch):
    sync = _load_sync()
    copy = tmp_path / "schemas" / "app-manifest"
    shutil.copytree(VENDOR, copy)
    (copy / "app-manifest.schema.json").write_text('{"edited": true}\n')
    monkeypatch.setattr(sync, "SCHEMA", copy / "app-manifest.schema.json")
    monkeypatch.setattr(sync, "STAMP", copy / "app-manifest.schema.stamp")
    monkeypatch.setattr(sync, "FIXTURES", copy / "fixtures")
    errs = sync.check(None)
    assert errs and "stamp" in errs[0]


def _fake_cloud(tmp_path: Path) -> Path:
    cloud = tmp_path / "cloud"
    src = cloud / "packages" / "app-manifest"
    shutil.copytree(VENDOR / "fixtures", src / "fixtures")
    shutil.copyfile(VENDOR / "app-manifest.schema.json", src / "app-manifest.schema.json")
    return cloud


def test_check_against_cloud_passes_when_identical(tmp_path):
    assert _load_sync().check(_fake_cloud(tmp_path)) == []


def test_check_against_cloud_fails_when_schema_differs(tmp_path):
    cloud = _fake_cloud(tmp_path)
    p = cloud / "packages" / "app-manifest" / "app-manifest.schema.json"
    p.write_text(p.read_text() + "\n")
    assert any("differs from the cloud" in e for e in _load_sync().check(cloud))


def test_check_against_cloud_fails_when_a_fixture_differs(tmp_path):
    cloud = _fake_cloud(tmp_path)
    (cloud / "packages" / "app-manifest" / "fixtures" / "valid" / "extra.json").write_text("{}")
    assert any("fixtures/valid" in e for e in _load_sync().check(cloud))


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
