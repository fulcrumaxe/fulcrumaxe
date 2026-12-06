#!/usr/bin/env python3
"""Vendor the cloud's workspace app manifest schema and conformance fixtures.

  sync-app-manifest.py --cloud PATH [--commit SHA]   copy from a cloud checkout and rewrite the stamp
  sync-app-manifest.py --check                       offline: schema bytes and the fixture set must match the stamp
  sync-app-manifest.py --check --cloud PATH          also: schema and fixtures must equal the cloud's files

The stamp (schemas/app-manifest/app-manifest.schema.stamp) records the sha256 of the vendored schema bytes, the sha256
of every vendored fixture, and where they came from: the cloud repo, the path and the cloud commit.

The cloud source may contain no symlink. Only regular *.json fixtures are copied. A sync builds the new tree in a
temporary directory next to the vendored one and swaps it in at the end, so a failure leaves the old files intact.
Exit codes: 0 ok, 1 out of sync, 2 bad input or a refused source.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENDOR = ROOT / "schemas" / "app-manifest"
SCHEMA = VENDOR / "app-manifest.schema.json"
STAMP = VENDOR / "app-manifest.schema.stamp"
FIXTURES = VENDOR / "fixtures"
CLOUD_REPO = "fulcrumaxe/fulcrumaxe-cloud"
SRC_DIR = "packages/app-manifest"
SRC_SCHEMA = f"{SRC_DIR}/app-manifest.schema.json"
KINDS = ("valid", "invalid", "zod-only")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")


class SyncError(Exception):
    pass


def sha256_bytes(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def vendored_fixtures() -> dict[str, str]:
    """Every file under the vendored fixtures dir (any type), relative name -> sha256."""
    out = {}
    if FIXTURES.is_dir():
        for f in sorted(FIXTURES.rglob("*")):
            if f.is_file() or f.is_symlink():
                out[f.relative_to(FIXTURES).as_posix()] = "symlink" if f.is_symlink() else sha256_bytes(f.read_bytes())
    return out


def _no_symlink_between(root: Path, p: Path) -> None:
    """Every component of p below root must exist and not be a symlink."""
    cur = root
    for part in p.relative_to(root).parts:
        cur = cur / part
        if cur.is_symlink():
            raise SyncError(f"refusing symlink in the cloud source: {cur}")


def read_source(cloud: Path) -> tuple[bytes, dict[str, bytes]]:
    """Return the cloud schema bytes and its fixtures (kind/name.json -> bytes), refusing any symlink."""
    if not cloud.is_dir():
        raise SyncError(f"--cloud is not a directory: {cloud}")
    root = cloud.resolve()
    schema = root / SRC_SCHEMA
    _no_symlink_between(root, schema)
    if not schema.is_file():
        raise SyncError(f"cloud schema not found at {schema}")
    fixtures: dict[str, bytes] = {}
    for kind in KINDS:
        d = root / SRC_DIR / "fixtures" / kind
        _no_symlink_between(root, d)
        if not d.is_dir():
            raise SyncError(f"cloud fixtures directory not found: {d}")
        for dirpath, dirnames, filenames in os.walk(d):
            for n in dirnames + filenames:
                p = Path(dirpath) / n
                if p.is_symlink():
                    raise SyncError(f"refusing symlink in the cloud source: {p}")
            for n in filenames:
                p = Path(dirpath) / n
                if n.endswith(".json") and p.is_file():
                    if root not in p.resolve().parents:
                        raise SyncError(f"fixture resolves outside the cloud checkout: {p}")
                    fixtures[p.relative_to(d.parent).as_posix()] = p.read_bytes()
    return schema.read_bytes(), fixtures


def check(cloud: Path | None) -> list[str]:
    errs = []
    try:
        stamp = json.loads(STAMP.read_text())
    except (OSError, ValueError) as e:
        return [f"cannot read stamp: {e}"]
    if not SCHEMA.is_file() or SCHEMA.is_symlink():
        return ["vendored schema is missing or a symlink"]
    if stamp.get("sha256") != sha256_bytes(SCHEMA.read_bytes()):
        errs.append("vendored schema bytes do not match the stamp sha256 (edited by hand? re-run with --cloud)")
    want, have = stamp.get("fixtures"), vendored_fixtures()
    if not isinstance(want, dict):
        errs.append("stamp has no fixtures map (re-run with --cloud)")
    else:
        for n in sorted(set(have) - set(want)):
            errs.append(f"fixture not in the stamp: {n}")
        for n in sorted(set(want) - set(have)):
            errs.append(f"fixture in the stamp is missing: {n}")
        for n in sorted(set(want) & set(have)):
            if want[n] != have[n]:
                errs.append(f"fixture bytes differ from the stamp: {n}")
    if cloud is not None:
        try:
            schema, fixtures = read_source(cloud)
        except SyncError as e:
            return errs + [str(e)]
        if schema != SCHEMA.read_bytes():
            errs.append("vendored schema differs from the cloud's file (re-sync)")
        if {n: sha256_bytes(b) for n, b in fixtures.items()} != have:
            errs.append("vendored fixtures differ from the cloud's (re-sync)")
    return errs


def sync(cloud: Path, commit: str | None) -> str:
    schema, fixtures = read_source(cloud)
    if commit is None:
        raise SyncError("--commit is required (the cloud commit the files came from)")
    if not COMMIT_RE.match(commit):
        raise SyncError(f"--commit must be 40 lowercase hex characters: {commit!r}")
    parent = VENDOR.parent
    parent.mkdir(parents=True, exist_ok=True)
    new = Path(tempfile.mkdtemp(dir=parent, prefix=".app-manifest-new-"))
    old = parent / f".app-manifest-old-{os.getpid()}"
    try:
        (new / SCHEMA.name).write_bytes(schema)
        for name, data in fixtures.items():
            dst = new / "fixtures" / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(data)
        for kind in KINDS:
            (new / "fixtures" / kind).mkdir(parents=True, exist_ok=True)
        stamp = {
            "sha256": sha256_bytes(schema),
            "fixtures": {n: sha256_bytes(b) for n, b in sorted(fixtures.items())},
            "source": {"repo": CLOUD_REPO, "path": SRC_SCHEMA, "commit": commit},
        }
        (new / STAMP.name).write_text(json.dumps(stamp, indent=2) + "\n")
        had_old = VENDOR.exists()
        if had_old:
            os.replace(VENDOR, old)
        try:
            os.replace(new, VENDOR)
        except OSError:
            if had_old:
                os.replace(old, VENDOR)
            raise
        shutil.rmtree(old, ignore_errors=True)
    finally:
        shutil.rmtree(new, ignore_errors=True)
    return f"synced from {CLOUD_REPO}@{commit}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cloud", type=Path, help="path to a cloud checkout")
    ap.add_argument("--commit", help="the cloud commit sha the files came from (40 hex); required when syncing")
    ap.add_argument("--check", action="store_true", help="verify instead of copying")
    a = ap.parse_args()
    try:
        if a.check:
            errs = check(a.cloud)
            for e in errs:
                print(f"FAIL: {e}", file=sys.stderr)
            print("app manifest schema: ok" if not errs else "app manifest schema: out of sync")
            return 1 if errs else 0
        if a.cloud is None:
            ap.error("--cloud is required unless --check")
        print(sync(a.cloud, a.commit))
        return 0
    except SyncError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    except OSError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
