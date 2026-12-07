"""The app interview's record (apps/<name>/app-spec.json) and the gate that refuses to build without it.

The interview is the first step of the app-builder skill: at most MAX_QUESTIONS questions, each answer one field of the spec.
The schema (schemas/app-spec/app-spec.schema.json) holds the shape; the scope values come from the vendored bridge registry,
the same list the permission lint and bundle validation use. `gate(app_dir)` is what the build path calls first: no spec, an
unreadable spec, a missing required answer or an invalid one means refused, with one sentence per problem.
Usage: python3 -m fx_engine.app_spec apps/<name>   (exit 0 accepted, 2 refused)
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

from fx_engine.app_bundle import registry

SCHEMA = Path(__file__).resolve().parent.parent / "schemas" / "app-spec" / "app-spec.schema.json"
SPEC_FILE = "app-spec.json"
MAX_QUESTIONS = 8

# (field, required, question). Order is the order the interview asks. The field set is a Team Lead ruling on D#473.
QUESTIONS: list[tuple[str, bool, str]] = [
    ("name", True, "What should the app be called?"),
    ("purpose", True, "What should the app do, and for whom?"),
    ("scopes", True, "Which of your data should it read or change?"),
    ("backend", True, "Does it need a server part (scheduled work, outside calls)?"),
    ("model_use", True, "Should it call an AI model?"),
    ("audience", False, "Who will use it?"),
    ("look", False, "Anything about how it should look?"),
    ("marketplace", False, "Offer it in the marketplace later?"),
]


def spec_errors(doc: object, folder: str | None = None) -> list[str]:
    """One sentence per problem; an empty list means the spec is acceptable. `folder` is apps/<name>'s name, which must match."""
    schema = json.loads(SCHEMA.read_text())
    errs = sorted(Draft202012Validator(schema).iter_errors(doc), key=lambda e: [str(p) for p in e.absolute_path])
    out = []
    for e in errs:
        if e.validator == "required":
            out.append(f"required answer missing: {e.message.split(' ')[0].strip(chr(39))}")
        else:
            out.append(f"{'/'.join(str(p) for p in e.absolute_path) or '(root)'}: {e.message}")
    if isinstance(doc, dict):
        known = set(registry()["scopes"])
        scopes = doc.get("scopes")
        bad = [s for s in scopes if isinstance(s, str) and s not in known] if isinstance(scopes, list) else []
        if bad:
            out.append(f"scopes: not in the scope list: {', '.join(bad)}")
        if folder is not None and isinstance(doc.get("name"), str) and doc["name"] != folder:
            out.append(f"name: {doc['name']!r} does not match the folder {folder!r}")
    return out


def gate(app_dir: Path) -> list[str]:
    """Refusal reasons for building the app in app_dir; an empty list means the build may go ahead."""
    path = Path(app_dir) / SPEC_FILE
    if not path.is_file():
        return [f"no {SPEC_FILE} in {app_dir}: run the app interview first, the engine does not build an app with no recorded intent"]
    try:
        doc = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        return [f"cannot read {SPEC_FILE}: {e}"]
    return spec_errors(doc, Path(app_dir).resolve().name)


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        print("usage: python3 -m fx_engine.app_spec <app folder>", file=sys.stderr)
        return 2
    reasons = gate(Path(argv[0]))
    for r in reasons:
        print(f"REFUSED: {r}")
    return 2 if reasons else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
