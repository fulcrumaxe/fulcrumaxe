"""Check a workspace app bundle (manifest plus files) the way the cloud's validator does, before anything is published.

Mirrors validateBundle in the cloud's packages/app-manifest/src/bundle.ts: same checks in the same order, same error
codes. Nothing is typed here that the vendored files hold: the caps, the backend folder and the reserved file name come from
schemas/app-bridge/registry.json; the path charset and length, the secret-name pattern and every manifest rule come from
schemas/app-manifest/app-manifest.schema.json. The one rule a JSON Schema cannot hold (secret names unique, egress_from_secret
naming declared secrets) is the only logic of its own. tests/backend/test_app_bundle.py holds it to the cloud's verdicts.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path

from fx_engine.app_manifest import VENDOR, manifest_validator

REGISTRY = Path(__file__).resolve().parent.parent / "schemas" / "app-bridge" / "registry.json"


@dataclass(frozen=True)
class BundleResult:
    code: str | None = None
    detail: str = ""

    @property
    def ok(self) -> bool:
        return self.code is None


def registry() -> dict:
    return json.loads(REGISTRY.read_text())


def _schema() -> dict:
    return json.loads((VENDOR / "app-manifest.schema.json").read_text())


def manifest_code(doc: object) -> BundleResult:
    """The first manifest fault as the cloud reports it (one named code), or ok."""
    schema = _schema()
    errs = list(manifest_validator().iter_errors(doc))
    if not errs:
        return _cross_field(doc)

    def at(e) -> list:
        path = list(e.absolute_path)
        if e.validator == "required":
            path.append(re.match(r"'([^']*)'", e.message).group(1))
        return path

    def order(e) -> list:  # the cloud's parser walks fields in schema order and reports unknown keys after them
        node, key = schema, []
        for p in at(e):
            if isinstance(p, int):
                key.append(p)
                node = node.get("items", {})
            else:
                names = list(node.get("properties", {}))
                key.append(names.index(p) if p in names else len(names))
                node = node.get("properties", {}).get(p, {})
        if e.validator == "additionalProperties":
            key.append(10**6)
        return key

    e = min(errs, key=order)
    p = at(e)
    if e.validator == "additionalProperties":
        return BundleResult("manifest_unknown_field", e.message)
    if p[:1] == ["scopes"] and len(p) == 2:
        return BundleResult("manifest_unknown_scope", "a requested scope is not one this system offers")
    if p == ["name"] and e.validator in ("required", "type"):
        return BundleResult("manifest_name_missing", "the manifest has no name")
    return BundleResult("manifest_invalid", f"{'.'.join(map(str, p)) or 'manifest'}: {e.message}")


def _cross_field(doc: dict) -> BundleResult:
    b = doc.get("backend")
    if b:
        names = [s["name"] for s in b["secrets"]]
        if len(set(names)) != len(names):
            return BundleResult("manifest_invalid", "backend.secrets: secret names must be unique")
        if not set(b["egress_from_secret"]) <= set(names):
            return BundleResult("manifest_invalid", "backend.egress_from_secret: names must be declared secrets")
    return BundleResult()


def _path_problem(p: str, pattern: re.Pattern, max_len: int) -> str | None:
    if p.startswith(("/", "\\")) or re.match(r"[A-Za-z]:", p):
        return "path_absolute"
    if ".." in re.split(r"[/\\]", p):
        return "path_traversal"
    if not p or len(p) > max_len or not pattern.fullmatch(p):
        return "path_invalid"
    return None


def validate_bundle(manifest: object, files: list[tuple[str, bytes]]) -> BundleResult:
    """Check a manifest and its files (path, bytes) against the schema and the caps. Pure: it reads and writes nothing."""
    m = manifest_code(manifest)
    if not m.ok:
        return m
    reg = registry()["constants"]
    caps, lay = reg["bundle"], reg["bundle_layout"]
    entry_schema = _schema()["properties"]["entry"]
    pattern, max_len = re.compile(entry_schema["pattern"]), entry_schema["maxLength"]
    backend_dir = lay["backend_dir"]

    if len(files) > caps["files"]:
        return BundleResult("bundle_too_many_files", f"more than {caps['files']} files")
    seen: set[str] = set()
    front = back = 0
    for path, data in files:
        bad = _path_problem(path, pattern, max_len)
        if bad:
            return BundleResult(bad, f"file path {path[:80]!r} is not allowed")
        if path == lay["reserved_path"]:
            return BundleResult("path_reserved", f"{path} is not a bundle file")
        if path.lower() in seen:
            return BundleResult("path_duplicate", f"{path} appears twice")
        seen.add(path.lower())
        if len(data) > caps["fileBytes"]:
            return BundleResult("bundle_file_too_large", f"{path} is over {caps['fileBytes']} bytes")
        if path.lower().startswith(backend_dir) and not path.startswith(backend_dir):
            return BundleResult("path_invalid", f"{backend_dir} must be spelled in lower case")
        if path.startswith(backend_dir):
            back += len(data)
        else:
            front += len(data)
    if front > caps["frontendBytes"]:
        return BundleResult("bundle_frontend_too_large", f"front end files total over {caps['frontendBytes']} bytes")
    if back > caps["backendBytes"]:
        return BundleResult("bundle_backend_too_large", f"backend files total over {caps['backendBytes']} bytes")

    entry, backend = manifest["entry"], manifest.get("backend")
    if entry.lower().startswith(backend_dir) or entry.lower() not in seen:
        return BundleResult("entry_missing", "the entry file is not a front end file in the bundle")
    if back > 0 and not backend:
        return BundleResult("backend_not_declared", f"files under {backend_dir} need a backend block")
    if backend and (not backend["entry"].startswith(backend_dir) or backend["entry"].lower() not in seen):
        return BundleResult("backend_entry_missing", f"the backend entry must be a file under {backend_dir}")
    return BundleResult()
