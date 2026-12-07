"""tests/backend/test_app_spec.py

The app interview's record and the build gate: a valid spec in at most 8 questions, every required answer missing means refused,
no spec means refused, and a mutation that removes the gate must fail. All offline.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))

from fx_engine import app_bundle, app_lint, app_spec  # noqa: E402

REQUIRED = ["name", "purpose", "scopes", "backend", "model_use"]
GOOD = {
    "name": "run-board",
    "purpose": "Show my team the latest pipeline runs.",
    "scopes": ["runs:read"],
    "backend": False,
    "model_use": "none",
}


def _app(tmp_path: Path, spec: object | None, name: str = "run-board") -> Path:
    d = tmp_path / name
    d.mkdir()
    (d / "manifest.json").write_text(json.dumps({"scopes": ["runs:read"]}))
    (d / "dist").mkdir()
    (d / "dist" / "a.js").write_text('call("runs.list")')
    if spec is not None:
        (d / "app-spec.json").write_text(json.dumps(spec))
    return d


def test_schema_is_a_valid_json_schema():
    Draft202012Validator.check_schema(json.loads(app_spec.SCHEMA.read_text()))


def test_the_interview_is_at_most_eight_questions_and_covers_every_schema_field():
    fields = [f for f, _, _ in app_spec.QUESTIONS]
    assert len(app_spec.QUESTIONS) <= app_spec.MAX_QUESTIONS == 8
    assert len(set(fields)) == len(fields)
    schema = json.loads(app_spec.SCHEMA.read_text())
    assert set(fields) == set(schema["properties"])
    assert [f for f, req, _ in app_spec.QUESTIONS if req] == REQUIRED == schema["required"]
    assert all(q.endswith("?") for _, _, q in app_spec.QUESTIONS)


def test_a_valid_spec_is_accepted_with_only_the_required_answers_and_with_all_eight():
    assert app_spec.spec_errors(GOOD) == []
    full = {**GOOD, "model_use": ["runs.list"], "audience": "team", "look": "dark, dense", "marketplace": True}
    assert len(full) == len(app_spec.QUESTIONS) and app_spec.spec_errors(full) == []


@pytest.mark.parametrize("field", REQUIRED)
def test_each_required_answer_missing_is_refused(field, tmp_path):
    spec = {k: v for k, v in GOOD.items() if k != field}
    assert app_spec.spec_errors(spec) == [f"required answer missing: {field}"]
    app = _app(tmp_path, spec)
    assert app_spec.gate(app) == [f"required answer missing: {field}"]
    assert app_lint.main([str(app)]) == 2
    assert app_spec.main([str(app)]) == 2


def test_no_spec_at_all_is_refused_with_a_clear_message(tmp_path, capsys):
    app = _app(tmp_path, None)
    reasons = app_spec.gate(app)
    assert len(reasons) == 1 and "no app-spec.json" in reasons[0] and "interview" in reasons[0]
    assert app_lint.main([str(app)]) == 2
    assert "REFUSED: no app-spec.json" in capsys.readouterr().err


def test_an_unreadable_spec_is_refused(tmp_path):
    app = _app(tmp_path, None)
    (app / "app-spec.json").write_text("{not json")
    assert app_spec.gate(app)[0].startswith("cannot read app-spec.json")


@pytest.mark.parametrize("patch,needle", [
    ({"scopes": ["not:a-scope"]}, "not in the scope list"),
    ({"name": "Bad Name"}, "name"),
    ({"name": "other"}, "does not match the folder"),
    ({"purpose": "short"}, "purpose"),
    ({"backend": "yes"}, "backend"),
    ({"model_use": []}, "model_use"),
    ({"model_use": "sometimes"}, "model_use"),
    ({"audience": "everyone"}, "audience"),
    ({"marketplace": "no"}, "marketplace"),
    ({"extra": 1}, "extra"),
])
def test_an_invalid_answer_is_refused(patch, needle, tmp_path):
    app = _app(tmp_path, {**GOOD, **patch})
    reasons = app_spec.gate(app)
    assert reasons and any(needle in r for r in reasons)


def test_scopes_come_from_the_registry_and_an_empty_list_is_allowed():
    reg_scopes = app_bundle.registry()["scopes"]
    assert app_spec.spec_errors({**GOOD, "scopes": reg_scopes}) == []
    assert app_spec.spec_errors({**GOOD, "scopes": []}) == []


def test_lint_runs_once_a_valid_spec_exists(tmp_path):
    assert app_lint.main([str(_app(tmp_path, GOOD))]) == 0


def test_mutation_removing_the_gate_makes_the_refusal_tests_fail(tmp_path, monkeypatch):
    """With the gate stubbed to accept, a build with no spec and a build with a missing answer both go ahead: that is the failure."""
    no_spec = _app(tmp_path, None)
    missing = _app(tmp_path, {k: v for k, v in GOOD.items() if k != "purpose"}, name="other-app")
    assert app_lint.main([str(no_spec)]) == 2 and app_lint.main([str(missing)]) == 2
    monkeypatch.setattr(app_lint, "gate", lambda app_dir: [])
    assert app_lint.main([str(no_spec)] ) != 2 or app_lint.main([str(missing)]) != 2
