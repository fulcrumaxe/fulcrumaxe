"""tests/backend/test_app_bundle.py

Bundle validation and the permission lint against the cloud's validator. The expected verdicts in app_bundle_cases.json were
produced by running the cloud's own validateBundle (see app_bundle_cloud_runner.ts); every vendored conformance fixture and 49
bundle cases must give the same accept or reject and the same error code. The expectations are pinned to the cloud source hashes
in the registry stamp, so a re-sync that changes the cloud's validator fails here until they are regenerated. A mutation test
drops one rule and requires a case to disagree. All offline.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))

from fx_engine import app_bundle, app_lint  # noqa: E402

CASES = json.loads((Path(__file__).parent / "app_bundle_cases.json").read_text())
FIXTURES = ROOT / "schemas" / "app-manifest" / "fixtures"
STAMP = json.loads((ROOT / "schemas" / "app-bridge" / "registry.stamp").read_text())


def _files(manifest: dict) -> list[tuple[str, bytes]]:
    out = [(manifest["entry"], b"x")]
    if manifest.get("backend"):
        out.append((manifest["backend"]["entry"], b"x"))
    return out


def _run(case: dict) -> str:
    r = app_bundle.validate_bundle(case["manifest"], [(f["path"], bytes(f["size"])) for f in case["files"]])
    return r.code or "ok"


def _fixture_verdict(name: str) -> str:
    doc = json.loads((FIXTURES / name).read_text())
    r = app_bundle.validate_bundle(doc, _files(doc) if isinstance(doc.get("entry"), str) else [])
    return r.code or "ok"


def test_expectations_are_pinned_to_the_cloud_sources_in_the_stamp():
    files = STAMP["source"]["files"]
    assert CASES["bundle_ts_sha256"] == files["packages/app-manifest/src/bundle.ts"]
    assert CASES["manifest_ts_sha256"] == files["packages/app-manifest/src/manifest.ts"]


def test_every_vendored_fixture_has_a_cloud_verdict():
    have = {f"{p.parent.name}/{p.name}" for p in FIXTURES.glob("*/*.json")}
    assert have == set(CASES["fixtures"])


@pytest.mark.parametrize("name", sorted(CASES["fixtures"]))
def test_fixture_verdict_and_code_match_the_cloud(name):
    assert _fixture_verdict(name) == CASES["fixtures"][name]


@pytest.mark.parametrize("case", CASES["cases"], ids=[c["name"] for c in CASES["cases"]])
def test_bundle_case_matches_the_cloud(case):
    assert _run(case) == case["expect"]


def test_every_code_the_cloud_can_return_is_covered_and_known():
    known = set(app_bundle.registry()["errors"]["bundle"])
    seen = {c["expect"] for c in CASES["cases"]} | set(CASES["fixtures"].values())
    assert seen - {"ok"} <= known
    assert known <= seen, f"no case exercises {sorted(known - seen)}"


def test_limits_come_from_the_vendored_registry(monkeypatch):
    reg = app_bundle.registry()
    reg["constants"]["bundle"]["fileBytes"] = 0
    monkeypatch.setattr(app_bundle, "registry", lambda: reg)
    assert _run(next(c for c in CASES["cases"] if c["name"] == "good")) == "bundle_file_too_large"


def test_path_rules_come_from_the_vendored_schema(monkeypatch):
    schema = app_bundle._schema()
    schema["properties"]["entry"]["maxLength"] = 5
    monkeypatch.setattr(app_bundle, "_schema", lambda: schema)
    good = next(c for c in CASES["cases"] if c["name"] == "good")
    assert _run(good) == "path_invalid"


def test_mutation_dropping_a_rule_makes_a_case_disagree(monkeypatch):
    """Each rule, removed alone, must be caught by at least one cloud-derived case."""
    real = app_bundle.validate_bundle
    base = {c["name"]: c for c in CASES["cases"]}

    def disagrees(mutated) -> bool:
        monkeypatch.setattr(app_bundle, "validate_bundle", mutated)
        try:
            return any(_run(c) != c["expect"] for c in CASES["cases"])
        finally:
            monkeypatch.setattr(app_bundle, "validate_bundle", real)

    assert not disagrees(real)
    # secret-name rules: drop the cross-field checks, then the pattern anchoring
    monkeypatch.setattr(app_bundle, "_cross_field", lambda doc: app_bundle.BundleResult())
    assert disagrees(real)
    monkeypatch.undo()
    # entry-path rules: let every path through
    monkeypatch.setattr(app_bundle, "_path_problem", lambda *a: None)
    assert disagrees(real)
    monkeypatch.undo()
    # caps: no file count limit
    reg = app_bundle.registry()
    reg["constants"]["bundle"]["files"] = 10**9
    monkeypatch.setattr(app_bundle, "registry", lambda: reg)
    assert disagrees(real) and _run(base["too-many-files"]) != "bundle_too_many_files"


# --- permission lint -------------------------------------------------------------------------------------------------------


def _lint(scopes: list[str], source: str):
    return app_lint.lint({"scopes": scopes}, {"dist/app.js": source})


def test_lint_flags_a_call_whose_scope_the_manifest_lacks():
    r = _lint(["runs:read"], 'bridge({ op: "runs.cancel", args: { id: "1" } }); bridge({ op: "runs.list", args: {} })')
    kinds = [(f.kind, f.scope, f.op) for f in r.findings]
    assert kinds == [("scope_missing", "runs:cancel", "runs.cancel")]
    assert r.findings[0].where == "dist/app.js:1"


def test_lint_flags_a_scope_no_call_uses():
    r = _lint(["runs:read", "work_items:read"], "call('runs.get')")
    assert [(f.kind, f.scope) for f in r.findings] == [("scope_unused", "work_items:read")]


def test_lint_passes_when_scopes_match_and_does_not_judge_scopes_without_ops():
    r = _lint(["runs:read", "backend:call"], "call('runs.list'); call(`runs.get`)")
    assert r.ok and r.unchecked == ["backend:call"]


def test_lint_every_registry_op_maps_to_a_scope_in_the_registry():
    reg = app_bundle.registry()
    assert {o["scope"] for o in reg["ops"]} <= set(reg["scopes"])
    for o in reg["ops"]:
        assert _lint([o["scope"]], f'call("{o["op"]}")').ok

def _spec_app(tmp_path: Path) -> Path:
    """An app folder holding a valid app-spec.json, which the lint now requires before it runs."""
    app = tmp_path / "demo-app"
    app.mkdir()
    spec = {"name": "demo-app", "purpose": "A demo app for the lint tests.", "scopes": [], "backend": False, "model_use": "none"}
    (app / "app-spec.json").write_text(json.dumps(spec))
    return app


def test_lint_cli_skips_backend_files_and_reports_exit_codes(tmp_path, capsys):
    app = _spec_app(tmp_path)
    (app / "dist").mkdir()
    (app / "server-dist").mkdir()
    (app / "manifest.json").write_text(json.dumps({"scopes": ["runs:read"]}))
    (app / "dist" / "a.js").write_text('call("runs.list")')
    (app / "server-dist" / "m.js").write_text('"runs.cancel"')
    assert app_lint.main([str(app)]) == 0
    (app / "dist" / "a.js").write_text("nothing")
    assert app_lint.main([str(app)]) == 1
    assert "runs:read" in capsys.readouterr().out
    assert app_lint.main([str(app / "missing")]) == 2


# --- lint: files and dynamic names the literal match cannot see ---------------------------------------------------------------


def _dynamic(source: str) -> list[str]:
    return app_lint.lint({"scopes": []}, {"dist/app.js": source}).dynamic


@pytest.mark.parametrize("source", [
    'bridge({ op: "runs." + name })',
    'bridge({ op: "runs" + ".cancel" })',
    "bridge({ op: `runs.${name}` })",
    "bridge({ op: `${family}.list` })",
    '[family, name].join(".")',
])
def test_lint_reports_op_names_built_at_run_time(source):
    assert _dynamic("\n" + source) == ["dist/app.js:2"]


def test_lint_does_not_warn_on_literal_calls_or_plain_templates():
    assert _dynamic('call("runs.list"); log(`hello ${who}`); "a" + "b"') == []


def test_lint_cli_prints_the_warning_without_failing_and_scans_json_svg_and_node_modules(tmp_path, capsys):
    app = _spec_app(tmp_path)
    (app / "manifest.json").write_text(json.dumps({"scopes": ["runs:read", "runs:cancel"]}))
    (app / "node_modules" / "dep").mkdir(parents=True)
    (app / "node_modules" / "dep" / "i.js").write_text('call("runs.list")')
    (app / "dist").mkdir()
    (app / "dist" / "a.json").write_text('{"op": "runs.cancel"}')
    (app / "dist" / "b.svg").write_text('<svg><script>x = "runs." + y</script></svg>')
    assert app_lint.main([str(app)]) == 0
    out = capsys.readouterr().out
    assert "WARN: dist/b.svg:1: dynamic_call_unchecked" in out and "FAIL" not in out
