#!/usr/bin/env python3
"""Vendor the cloud's workspace app manifest schema and conformance fixtures.

  sync-app-manifest.py --cloud PATH [--commit SHA]   copy from a cloud checkout and rewrite the stamp
  sync-app-manifest.py --check                       offline: the vendored schema bytes must match the stamp
  sync-app-manifest.py --check --cloud PATH          also: schema and fixtures must equal the cloud's files

The stamp (schemas/app-manifest/app-manifest.schema.stamp) records the sha256 of the vendored schema bytes and
where they came from: the cloud repo, the path and the cloud commit.
"""
import argparse
import hashlib
import json
import shutil
import subprocess
import sys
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


def sha256(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def tree(d: Path) -> dict:
    return {str(f.relative_to(d)): f.read_bytes() for f in sorted(d.rglob("*.json"))} if d.is_dir() else {}


def check(cloud: Path | None) -> list[str]:
    errs = []
    try:
        stamp = json.loads(STAMP.read_text())
    except (OSError, ValueError) as e:
        return [f"cannot read stamp: {e}"]
    if not SCHEMA.is_file():
        return ["vendored schema is missing"]
    if stamp.get("sha256") != sha256(SCHEMA):
        errs.append("vendored schema bytes do not match the stamp sha256 (edited by hand? re-run with --cloud)")
    if cloud is not None:
        src = cloud / SRC_SCHEMA
        if not src.is_file():
            errs.append(f"cloud schema not found at {src}")
        elif src.read_bytes() != SCHEMA.read_bytes():
            errs.append("vendored schema differs from the cloud's file (re-sync)")
        for k in KINDS:
            if tree(cloud / SRC_DIR / "fixtures" / k) != tree(FIXTURES / k):
                errs.append(f"vendored fixtures/{k} differ from the cloud's (re-sync)")
    return errs


def sync(cloud: Path, commit: str | None) -> None:
    if commit is None:
        commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=cloud, capture_output=True, text=True, check=True).stdout.strip()
    shutil.copyfile(cloud / SRC_SCHEMA, SCHEMA)
    for k in KINDS:
        dst = FIXTURES / k
        shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(cloud / SRC_DIR / "fixtures" / k, dst)
    stamp = {"sha256": sha256(SCHEMA), "source": {"repo": CLOUD_REPO, "path": SRC_SCHEMA, "commit": commit}}
    STAMP.write_text(json.dumps(stamp, indent=2) + "\n")
    print(f"synced from {CLOUD_REPO}@{commit}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cloud", type=Path, help="path to a cloud checkout")
    ap.add_argument("--commit", help="cloud commit sha to record (default: HEAD of --cloud)")
    ap.add_argument("--check", action="store_true", help="verify instead of copying")
    a = ap.parse_args()
    if a.check:
        errs = check(a.cloud)
        for e in errs:
            print(f"FAIL: {e}", file=sys.stderr)
        print("app manifest schema: ok" if not errs else "app manifest schema: out of sync")
        return 1 if errs else 0
    if a.cloud is None:
        ap.error("--cloud is required unless --check")
    VENDOR.mkdir(parents=True, exist_ok=True)
    sync(a.cloud, a.commit)
    return 0


if __name__ == "__main__":
    sys.exit(main())
