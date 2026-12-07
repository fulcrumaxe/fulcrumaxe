"""tests/backend/test_app_bridge_reference.py

The app-builder reference against the vendored cloud registry: the reference lists every op, scope and error code the
registry holds, a registry that gains one fails until the reference is re-rendered, no figure is typed by hand, and the
extractor reads the cloud's source shapes. All offline.
"""
from __future__ import annotations

import copy
import importlib.util
import json
import re
import shutil
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent
SKILL = ROOT / ".agents" / "skills" / "app-builder"


def _load():
    spec = importlib.util.spec_from_file_location("sync_app_bridge_registry", ROOT / "scripts" / "sync-app-bridge-registry.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


sync = _load()
REG = json.loads((ROOT / "schemas" / "app-bridge" / "registry.json").read_text())
REFERENCE = (SKILL / "reference.md").read_text()
TEMPLATE = (SKILL / "reference.src.md").read_text()


def test_offline_check_passes():
    assert sync.check(None) == []


def test_reference_lists_every_op_scope_and_error_code():
    prose = re.sub(r"```.*?```", "", REFERENCE, flags=re.S)
    ticked = set(re.findall(r"`([^`\n]+)`", prose))
    errs = REG["errors"]
    codes = list(errs["shell"]) + errs["bundle"] + errs["backend_states"] + errs["backend_state_codes"] + errs["backend_stop_reasons"]
    for name in [o["op"] for o in REG["ops"]] + REG["scopes"] + codes + [errs["scope_refusal_pattern"]]:
        assert name in ticked, f"reference lacks {name}"


def test_registry_gaining_an_op_scope_or_code_fails_until_rerendered(tmp_path, monkeypatch):
    for mutate in (
        lambda r: r["ops"].append({**r["ops"][0], "op": "runs.archive"}),
        lambda r: r["scopes"].append("runs:archive"),
        lambda r: r["errors"]["shell"].update({"new_code": "A new refusal."}),
        lambda r: r["errors"]["bundle"].append("bundle_new"),
    ):
        reg = copy.deepcopy(REG)
        mutate(reg)
        assert sync.render(TEMPLATE, reg) != REFERENCE


def test_check_fails_on_stale_reference_and_edited_registry(tmp_path, monkeypatch):
    v = tmp_path / "schemas" / "app-bridge"
    shutil.copytree(ROOT / "schemas" / "app-bridge", v)
    skill = tmp_path / "skill"
    shutil.copytree(SKILL, skill)
    for name, val in (("VENDOR", v), ("REGISTRY", v / "registry.json"), ("STAMP", v / "registry.stamp"),
                      ("TEMPLATE", skill / "reference.src.md"), ("REFERENCE", skill / "reference.md")):
        monkeypatch.setattr(sync, name, val)
    assert sync.check(None) == []
    (skill / "reference.md").write_text(REFERENCE + "\nhand edit\n")
    assert any("reference.md is out of date" in e for e in sync.check(None))
    (skill / "reference.md").write_text(REFERENCE)
    reg = copy.deepcopy(REG)
    reg["ops"].append({**reg["ops"][0], "op": "runs.archive"})
    (v / "registry.json").write_text(json.dumps(reg, indent=2, sort_keys=True) + "\n")
    errs = sync.check(None)
    assert any("stamp" in e for e in errs) and any("reference.md is out of date" in e for e in errs)


def test_stamp_records_source_and_every_source_file():
    stamp = json.loads((ROOT / "schemas" / "app-bridge" / "registry.stamp").read_text())
    assert re.fullmatch(r"[0-9a-f]{40}", stamp["source"]["commit"])
    assert set(stamp["source"]["files"]) == set(sync.SOURCES.values())


# --- no statement contradicts a constant -------------------------------------------------------------------------------


def test_template_types_no_figure_by_hand():
    assert [e for e in sync.lint_template(TEMPLATE, REG) if "typed by hand" in e] == []


@pytest.mark.parametrize("line", ["Files may total 9 MB.", "Tokens last 600 seconds.", "At most 50 files.", "Use 99% CPU."])
def test_lint_catches_a_hand_typed_figure(line):
    assert any("typed by hand" in e for e in sync.lint_template(TEMPLATE + "\n" + line + "\n", REG))


def test_lint_catches_an_unknown_op_and_scope():
    errs = sync.lint_template(TEMPLATE + "\nCall `runs.delete` with `runs:delete`.\n", REG)
    assert any("`runs.delete`" in e for e in errs) and any("`runs:delete`" in e for e in errs)


def test_reference_figures_are_the_registry_constants():
    c = REG["constants"]
    assert f"{c['bridge']['window_per_minute']} calls a minute" in REFERENCE
    assert f"{c['backend']['memory_mb']} MB" in REFERENCE and f"{c['backend']['job_bytes']} bytes" in REFERENCE
    assert f"{c['bundle']['frontendBytes'] // 1048576} MiB" in REFERENCE


def test_pending_marker_must_go_when_identity_token_lands():
    reg = copy.deepcopy(REG)
    reg["ops"].append({**reg["ops"][0], "op": "identity.token", "scope": "identity:token"})
    assert any("identity.token is now in the registry" in e for e in sync.lint_template(TEMPLATE, reg))


# --- extraction from the cloud's source shapes ---------------------------------------------------------------------------

OPS_TS = '''export const OP_TABLE: readonly OpRow[] = [
  read("runs.list", "runs:read", "listRuns", "pipeline", [], ["status", ...LIST]),
  read("runs.get", "runs:read", "getRun", "pipeline", ["id"]),
  { op: "runs.cancel", cls: "dispatch", scope: "runs:cancel", operationId: "cancelRun", surface: "pipeline", writes: true, params: ["id"], input: "none", inputKeys: [] },
  { op: "engine.command", cls: "confirm", scope: "engine:commands:send", surface: "engine", writes: true, params: [], input: "none", inputKeys: [] },
];
'''


def test_extract_ops_reads_every_row_and_refuses_a_row_it_cannot_parse():
    rows = sync.extract_ops(OPS_TS)
    assert [r["op"] for r in rows] == ["runs.list", "runs.get", "runs.cancel", "engine.command"]
    assert rows[0]["input_keys"] == ["status", "limit", "cursor"] and rows[2]["writes"] and rows[3]["class"] == "confirm"
    with pytest.raises(sync.SyncError):
        sync.extract_ops(OPS_TS.replace("];", '  { op: "runs.odd", cls: "dispatch" },\n];'))


def test_number_expressions_are_plain_arithmetic_only():
    assert sync._num("5 * 1024 * 1024") == 5242880 and sync._num("30_000") == 30000
    with pytest.raises(sync.SyncError):
        sync._num("__import__('os')")


def test_sync_refuses_a_bad_commit_and_a_missing_cloud(tmp_path):
    with pytest.raises(sync.SyncError):
        sync.sync(tmp_path, "abc")
    with pytest.raises(sync.SyncError):
        sync.extract(tmp_path / "nope")
