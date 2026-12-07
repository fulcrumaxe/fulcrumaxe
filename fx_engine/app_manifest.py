"""Validate a workspace app manifest against the vendored cloud JSON Schema.

The schema is vendored by scripts/sync-app-manifest.py. It cannot express the cross-field rules the cloud's
validator holds in code (see CROSS_FIELD_EXCEPTIONS); the engine does not re-implement them here.
"""
from __future__ import annotations

import json
import re
from pathlib import Path

from jsonschema import Draft202012Validator, ValidationError, validators

VENDOR = Path(__file__).resolve().parent.parent / "schemas" / "app-manifest"

# Fixtures the cloud rejects through a rule a JSON Schema cannot hold; the engine's schema check accepts them.
CROSS_FIELD_EXCEPTIONS = {
    "egress-secret-undeclared.json": "egress_from_secret names a secret the manifest does not declare (cross-field rule, enforced by the cloud's validator only)",
}


def _pattern(validator, pattern, instance, schema):
    # JSON Schema patterns are unanchored searches; the cloud's are whole-string tests, and Python's `$` also matches before a
    # trailing newline (so "A\n" would pass a secret-name pattern the cloud refuses). Match the whole string instead.
    if isinstance(instance, str) and not re.fullmatch(pattern, instance):
        yield ValidationError(f"{instance!r} does not match {pattern!r}")


_Validator = validators.extend(Draft202012Validator, {"pattern": _pattern})


def manifest_validator() -> Draft202012Validator:
    return _Validator(json.loads((VENDOR / "app-manifest.schema.json").read_text()))


_validator = manifest_validator


def manifest_errors(doc: object) -> list[str]:
    """Return one sentence per schema violation; an empty list means the schema accepts the document."""
    errs = sorted(_validator().iter_errors(doc), key=lambda e: [str(p) for p in e.absolute_path])
    return [f"{'/'.join(str(p) for p in e.absolute_path) or '(root)'}: {e.message}" for e in errs]


def manifest_is_valid(doc: object) -> bool:
    return not manifest_errors(doc)
