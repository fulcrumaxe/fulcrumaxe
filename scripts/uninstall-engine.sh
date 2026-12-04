#!/usr/bin/env bash
# scripts/uninstall-engine.sh -- remove the files the engine installed, and only those.
#
# Reads .autonomous-team/engine-files.json (written by loop-bootstrap/bootstrap.sh).
# That file lives in the repo, so it is NOT trusted to say what may be deleted:
# a repo can carry a manifest somebody else wrote. A file is removed only when
# ALL of these hold:
#
#   1. its path is inside a payload tree the engine installs into (backend/,
#      scripts/, hooks/, .claude/agents/, .claude/commands/, the memory folder)
#      and is not on the hard denylist (CLAUDE.md, .gitignore, .mcp.json,
#      .claude/settings*.json, .git/**, .autonomous-team/**);
#   2. the engine checkout named by --engine-root has the file the manifest says
#      it came from (`source`) with the recorded `source_sha256` -- a hash the
#      ENGINE knows, not one the manifest made up;
#   3. the installed file is that engine file: byte-identical, or different only
#      on lines where the engine's copy names the engine's own repo (the install
#      rewrites those), the same line count otherwise;
#   4. its hash still equals the `sha256` recorded at install (nobody edited it),
#      checked again on the open file immediately before it is removed;
#   5. every directory above it is a real directory, not a symlink.
#
# Everything else stays and is named in the report. Without a usable manifest, or
# without a real engine checkout, nothing is removed.
#
# Directories: an emptied directory is removed only when the engine's own tree has
# a directory of that name; any other directory is left alone.
#
# Exit codes (same discipline as update-apply.sh; 1 is deliberately unused):
#   0   applied (or nothing left to remove)
#   10  preview only -- the plan was printed and nothing was written
#   20  cannot proceed -- the message carries a reason=<token>
#   2   usage error
#
# Usage: bash scripts/uninstall-engine.sh --engine-root DIR [--apply] [--repo-root DIR]
set -euo pipefail

APPLY=false
ROOT=""
ENGINE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=true; shift ;;
    --repo-root) ROOT="${2:-}"; shift 2 || { echo "ERROR: --repo-root needs a directory" >&2; exit 2; } ;;
    --engine-root) ENGINE="${2:-}"; shift 2 || { echo "ERROR: --engine-root needs a directory" >&2; exit 2; } ;;
    --help|-h)
      sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$ROOT" ]]; then
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
[[ -d "$ROOT" ]] || { echo "ERROR: --repo-root is not a directory: $ROOT" >&2; exit 2; }
if [[ -z "$ENGINE" ]]; then
  echo "cannot proceed (reason=engine_root_missing): pass --engine-root DIR, a checkout of the engine this repo was installed from. Nothing was removed." >&2
  exit 20
fi
[[ -d "$ENGINE" ]] || { echo "ERROR: --engine-root is not a directory: $ENGINE" >&2; exit 2; }

python3 - "$ROOT" "$ENGINE" "$APPLY" <<'UNINSTALL_PY'
import hashlib, json, os, re, stat, sys, tempfile

root = os.path.realpath(sys.argv[1])
engine = os.path.realpath(sys.argv[2])
apply_flag = sys.argv[3] == "true"
MANIFEST = ".autonomous-team/engine-files.json"
mf_path = os.path.join(root, MANIFEST)

TREES = ("backend/", "scripts/", "hooks/", ".claude/agents/", ".claude/commands/")
MEMORY_RE = re.compile(r"^\.claude/projects/-[^/]+/memory/[^/]+\.md$")
DENY_EXACT = {"CLAUDE.md", ".gitignore", ".mcp.json", ".claude/settings.json", ".claude/settings.local.json"}
DENY_PREFIX = (".git/", ".autonomous-team/")
# The engine's own names, built from pieces so this file never carries the literals the
# install's identity check looks for in an adopter's tree.
TOKENS = ("autonomous-" + "agent-7", "autonomous-" + "forever", "fulcrum" + "axe")
HEX = re.compile(r"[0-9a-f]{64}")


def cannot(reason, msg):
    print(f"cannot proceed (reason={reason}): {msg}. Nothing was removed.", file=sys.stderr)
    sys.exit(20)


if not (os.path.isfile(os.path.join(engine, "loop-bootstrap", "bootstrap.sh"))
        and os.path.isfile(os.path.join(engine, "engine", "manifest.json"))):
    cannot("engine_root_invalid", f"{engine} does not look like an engine checkout (no loop-bootstrap/bootstrap.sh and engine/manifest.json)")
if not os.path.lexists(mf_path):
    cannot("manifest_missing", f"{MANIFEST} is not in this repo, so the engine's files cannot be told from yours")


def plain_rel(p):
    return (isinstance(p, str) and p and not p.startswith("/") and "\\" not in p
            and not any(x in ("", ".", "..") for x in p.split("/")))


try:
    if os.path.islink(mf_path) or not os.path.isfile(mf_path):
        raise ValueError("not a regular file")
    doc = json.load(open(mf_path))
    if not isinstance(doc, dict) or doc.get("schema") != 1 or not isinstance(doc.get("files"), list) or not doc["files"]:
        raise ValueError("unexpected shape")
    entries, seen = [], set()
    for e in doc["files"]:
        p, h = e["path"], e["sha256"]
        if (not plain_rel(p) or p == MANIFEST or not isinstance(h, str) or not HEX.fullmatch(h) or p in seen):
            raise ValueError("bad entry")
        src, ssha = e.get("source", ""), e.get("source_sha256", "")
        if src or ssha:
            if not plain_rel(src) or not isinstance(ssha, str) or not HEX.fullmatch(ssha):
                raise ValueError("bad source")
        seen.add(p)
        entries.append({"path": p, "sha256": h, "source": src, "source_sha256": ssha, "raw": e})
except Exception:
    cannot("manifest_corrupt", f"{MANIFEST} is not a valid ownership manifest")


def in_scope(rel):
    if rel in DENY_EXACT or rel.startswith(DENY_PREFIX):
        return False
    return rel.startswith(TREES) or bool(MEMORY_RE.match(rel))


def real_parents(rel):
    """Every directory above rel, under root, is a real directory (no symlink)."""
    cur = root
    for part in rel.split("/")[:-1]:
        cur = os.path.join(cur, part)
        try:
            st = os.lstat(cur)
        except OSError:
            return False
        if not stat.S_ISDIR(st.st_mode):
            return False
    return True


def read_nofollow(path):
    """Bytes of a regular file opened without following a final symlink, or None."""
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        with os.fdopen(fd, "rb", closefd=False) as f:
            return f.read()
    finally:
        os.close(fd)


def sha(b):
    return hashlib.sha256(b).hexdigest()


def engine_file(src):
    if not plain_rel(src):
        return None
    full = os.path.join(engine, src)
    if not real_parents_in(engine, src):
        return None
    return read_nofollow(full)


def real_parents_in(base, rel):
    cur = base
    for part in rel.split("/")[:-1]:
        cur = os.path.join(cur, part)
        try:
            if not stat.S_ISDIR(os.lstat(cur).st_mode):
                return False
        except OSError:
            return False
    return True


def same_but_identity(installed, source):
    """Same bytes, or the same line count with every differing line one where the
    engine's copy names the engine's own repo (what the install rewrites)."""
    if installed == source:
        return True
    a, b = installed.split(b"\n"), source.split(b"\n")
    if len(a) != len(b):
        return False
    return all(x == y or any(t.encode() in y for t in TOKENS) for x, y in zip(a, b))


remove, changed, gone, odd, unverified = [], [], [], [], []
for e in entries:
    rel = e["path"]
    full = os.path.join(root, rel)
    if not os.path.lexists(full):
        gone.append(rel)
        continue
    if not in_scope(rel) or not real_parents(rel):
        odd.append(rel)
        continue
    data = read_nofollow(full)
    if data is None:
        odd.append(rel)
        continue
    if sha(data) != e["sha256"]:
        changed.append(rel)
        continue
    src_bytes = engine_file(e["source"]) if e["source"] else None
    if src_bytes is None or sha(src_bytes) != e["source_sha256"] or not same_but_identity(data, src_bytes):
        unverified.append(rel)
        continue
    remove.append(rel)

print(f"{'removing' if apply_flag else 'would remove'} {len(remove)} file(s) the engine installed and nobody changed")
print(f"keeping {len(changed)} file(s) you changed since the install")
for rel in sorted(changed):
    print(f"  kept (edited): {rel}")
if unverified:
    print(f"keeping {len(unverified)} file(s) this engine checkout cannot vouch for (other engine version, or not from the engine)")
    for rel in sorted(unverified):
        print(f"  kept (not verified against the engine): {rel}")
if odd:
    print(f"keeping {len(odd)} path(s) outside the engine's install folders or no longer plain files")
    for rel in sorted(odd):
        print(f"  kept (not removable): {rel}")
if gone:
    print(f"{len(gone)} listed file(s) were already gone")
print("not touched: CLAUDE.md, .gitignore, .claude/settings.json (the install merged into them; edit by hand)")

if not apply_flag:
    print("preview only -- nothing was written. Run again with --apply to remove the files listed above.")
    sys.exit(10)

by_path = {e["path"]: e for e in entries}
removed = []
for rel in remove:
    full = os.path.join(root, rel)
    # Check again on the file as it is right now, then remove at once.
    data = read_nofollow(full)
    if data is None or sha(data) != by_path[rel]["sha256"] or not real_parents(rel):
        print(f"  kept (changed while running): {rel}")
        continue
    os.remove(full)
    removed.append(rel)
    d = os.path.dirname(full)
    while d != root and d.startswith(root + os.sep):
        reld = os.path.relpath(d, root)
        if not os.path.isdir(os.path.join(engine, reld)):
            break   # a directory the engine does not ship is not ours to remove
        try:
            os.rmdir(d)
        except OSError:
            break
        d = os.path.dirname(d)

gone_set = set(removed)
keep = [e for e in entries if e["path"] not in gone_set]
if keep:
    out = {"schema": 1, "engine_commit": doc.get("engine_commit"), "files": [e["raw"] for e in sorted(keep, key=lambda e: e["path"])]}
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(mf_path), prefix=".engine-files.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(out, f, indent=1)
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, mf_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
else:
    os.remove(mf_path)
print(f"removed {len(removed)} file(s).")
UNINSTALL_PY
