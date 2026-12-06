#!/usr/bin/env bash
# scripts/fx-doctor.sh -- read-only checks on a repo the engine is, or is about to be, installed into.
#
#   bash scripts/fx-doctor.sh collisions [--engine-root DIR] [--repo-root DIR] [--repo OWNER/NAME]
#
# collisions lists, without writing anything:
#   1. clashes        paths where the engine's files would replace files of yours
#                     (needs --engine-root: it asks that checkout's bootstrap for its
#                     --dry-run plan, which writes nothing). With an ownership manifest
#                     only files the manifest does not list count; without one, every
#                     file that would be replaced.
#   2. edited         files the engine installed (per .autonomous-team/engine-files.json)
#                     whose content has since changed. An update would save yours first.
#   3. links          symbolic links under the engine's install folders, or standing in for
#                     a root file the engine edits. Bootstrap and uninstall refuse to go
#                     through them.
#   4. markers        CLAUDE.md or .gitignore with a missing, doubled or misordered engine
#                     marker; a root file that is not valid JSON or not a regular file
#                     (needs --engine-root: the marker rules live in the engine checkout).
#
# The repo's text and the engine checkout are only read. --repo is the slug the plan is
# computed with (default: the "repo" in .autonomous-team/project.json). No environment
# variable changes what is checked.
#
# Exit codes:
#   0   nothing found, every check ran
#   10  findings were listed (any of the four sections)
#   20  no findings, but a check could not run (message carries reason=<token>)
#   2   usage error
set -euo pipefail

SUB="${1:-}"
[[ "$SUB" == "--help" || "$SUB" == "-h" ]] && { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0; }
if [[ "$SUB" != "collisions" ]]; then
  echo "usage: fx-doctor.sh collisions [--engine-root DIR] [--repo-root DIR] [--repo OWNER/NAME]" >&2
  exit 2
fi
shift
ROOT=""; ENGINE=""; SLUG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo-root) ROOT="${2:-}"; shift 2 || { echo "ERROR: --repo-root needs a directory" >&2; exit 2; } ;;
    --engine-root) ENGINE="${2:-}"; shift 2 || { echo "ERROR: --engine-root needs a directory" >&2; exit 2; } ;;
    --repo) SLUG="${2:-}"; shift 2 || { echo "ERROR: --repo needs OWNER/NAME" >&2; exit 2; } ;;
    *) echo "ERROR: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [[ -z "$ROOT" ]]; then
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
[[ -d "$ROOT" ]] || { echo "ERROR: --repo-root is not a directory: $ROOT" >&2; exit 2; }
[[ -z "$ENGINE" || -d "$ENGINE" ]] || { echo "ERROR: --engine-root is not a directory: $ENGINE" >&2; exit 2; }

exec python3 -B - "$ROOT" "$ENGINE" "$SLUG" <<'DOCTOR_PY'
import hashlib, json, os, re, stat, subprocess, sys

sys.dont_write_bytecode = True
os.environ.pop("FX_TARGET_ROOT", None)
root = os.path.realpath(sys.argv[1])
engine = os.path.realpath(sys.argv[2]) if sys.argv[2] else ""
slug = sys.argv[3]
MANIFEST = ".autonomous-team/engine-files.json"
# ".fulcrumaxe/engine" is the layout 2 engine tree (NS-B4); absent on a layout 1 install.
TREES = ("fx_engine", "scripts", "hooks", ".fulcrumaxe/engine", ".claude/agents", ".claude/commands", ".claude/projects")
ROOT_FILES = ("CLAUDE.md", ".gitignore", ".mcp.json", ".claude/settings.json", "requirements.txt", "requirements-fulcrumaxe.txt")
TL = ("<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->", "<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->")
TL2 = ("<!-- FULCRUMAXE:BEGIN v2 -->", "<!-- FULCRUMAXE:END -->")
GI = ("# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>", "# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<")
HEX = re.compile(r"[0-9a-f]{64}")

findings = 0
not_run = []     # (reason, text)


def section(title, items, none="none"):
    global findings
    print(f"{title}: {len(items) if items else none}")
    for it in items:
        print(f"  {it}")
    findings += len(items)


# 0. is the engine checkout a real one?
engine_ok = bool(engine) and all(os.path.isfile(os.path.join(engine, p)) for p in
                                 ("loop-bootstrap/bootstrap.sh", "loop-bootstrap/root_files.py", "engine/manifest.json"))
if not engine:
    not_run.append(("engine_root_missing", "clashes and markers (pass --engine-root DIR, a checkout of the engine)"))
elif not engine_ok:
    not_run.append(("engine_root_invalid", f"clashes and markers ({engine} does not look like an engine checkout)"))

# Pipes, sockets and device nodes in the install folders or at a root file: the engine's
# dry run reads these paths and could wait on them forever, so it is not started.
odd_nodes = []
for tree in TREES:
    for cur, dirs, files in os.walk(os.path.join(root, tree), followlinks=False):
        for n in files:
            full = os.path.join(cur, n)
            try:
                m = os.lstat(full).st_mode
            except OSError:
                continue
            if not (stat.S_ISREG(m) or stat.S_ISLNK(m) or stat.S_ISDIR(m)):
                odd_nodes.append(os.path.relpath(full, root))
for rel in ROOT_FILES + (MANIFEST,):
    try:
        m = os.lstat(os.path.join(root, rel)).st_mode
    except OSError:
        continue
    if not (stat.S_ISREG(m) or stat.S_ISLNK(m) or stat.S_ISDIR(m)):
        odd_nodes.append(rel)
if odd_nodes:
    engine_ok_for_dry_run = False
    not_run.append(("non_regular_file", "clashes (the engine's dry run was not started: " + ", ".join(sorted(set(odd_nodes))[:5]) + " is a pipe, socket or device)"))
else:
    engine_ok_for_dry_run = True

# 1. clashes: the engine's own dry-run plan
clashes = []
if engine_ok and engine_ok_for_dry_run:
    if not slug:
        try:
            with open(os.path.join(root, ".autonomous-team/project.json")) as f:
                cand = json.load(f).get("repo", "")
            if isinstance(cand, str) and re.fullmatch(r"[\w.-]+/[\w.-]+", cand):
                slug = cand
        except Exception:
            pass
    if not slug:
        slug = "unknown/unknown"
        print("note: no --repo and no repo in .autonomous-team/project.json; lines that name the repo may show as clashes")
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
    try:
        r = subprocess.run(["bash", os.path.join(engine, "loop-bootstrap/bootstrap.sh"), "--dry-run", "--repo", slug, root],
                           capture_output=True, text=True, env=env, timeout=300)
        text, rc = r.stdout + "\n" + r.stderr, r.returncode
    except Exception as exc:
        text, rc = "", -1
        not_run.append(("dry_run_failed", f"clashes ({exc})"))
    if rc in (0, 3):
        valid = "ownership manifest: valid" in text
        update = "already carries an install" in text
        names = re.findall(r"^    (not-engine-owned|replaced): (.+)$", text, re.M)
        if valid:
            clashes = [f"{n}  (yours; the engine would replace it)" for k, n in names if k == "not-engine-owned"]
        else:
            tag = "older install without a manifest, cannot tell yours from the engine's" if update else "yours; the engine would replace it"
            clashes = [f"{n}  ({tag})" for k, n in names if k == "replaced"]
        in_way = False
        for ln in text.splitlines():
            if "are the wrong kind for this install" in ln:
                in_way = True
            elif in_way and ln.startswith("  "):
                clashes.append(f"{ln.strip()}  (in the way; --adopt cannot override)")
            elif in_way:
                in_way = False
    elif rc != -1:
        tail = [l for l in text.splitlines() if l.strip()][-1:] or [""]
        not_run.append(("dry_run_refused", f"clashes (the engine's dry run exited {rc}: {tail[0].strip()[:160]})"))
section("clashes (engine files that would replace yours)", clashes)

# 2. owned files the user edited
edited, links = [], []
mf = os.path.join(root, MANIFEST)
entries = []
if os.path.lexists(mf):
    try:
        if os.path.islink(mf) or os.path.islink(os.path.join(root, ".autonomous-team")) or not os.path.isfile(mf):
            raise ValueError("not a regular file")
        d = json.load(open(mf))
        if not isinstance(d, dict) or d.get("schema") != 1 or not isinstance(d.get("files"), list):
            raise ValueError("unexpected shape")
        for e in d["files"]:
            p, h = e["path"], e["sha256"]
            if (not isinstance(p, str) or not p or p.startswith("/") or "\\" in p
                    or any(x in ("", ".", "..") for x in p.split("/")) or not HEX.fullmatch(h)):
                raise ValueError("bad entry")
            entries.append((p, h))
    except Exception as exc:
        edited.append(f"{MANIFEST}: unusable ({exc}); the engine treats it as absent")
        entries = []


def parents_real(rel):
    cur = root
    for part in rel.split("/")[:-1]:
        cur = os.path.join(cur, part)
        try:
            if not stat.S_ISDIR(os.lstat(cur).st_mode):
                return False
        except OSError:
            return False
    return True


for p, h in entries:
    full = os.path.join(root, p)
    if not os.path.lexists(full) or not parents_real(p) or os.path.islink(full):
        continue   # gone is not a collision; links are listed in section 3
    try:
        # O_NONBLOCK: a pipe planted at a listed path must not hang the open.
        fd = os.open(full, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        edited.append(f"{p}  (not a regular file or cannot be opened; left alone)")
        continue
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            edited.append(f"{p}  (not a regular file: a pipe, socket or device; left alone)")
            continue
        with os.fdopen(os.dup(fd), "rb") as f:
            cur = hashlib.sha256(f.read()).hexdigest()
    finally:
        os.close(fd)
    if cur != h:
        edited.append(f"{p}  (changed since the install; an update would save your copy first)")
section("edited (installed by the engine, changed since)", edited)

# 3. links under the install folders and in place of root files
for tree in TREES:
    top = os.path.join(root, tree)
    if os.path.islink(top):
        links.append(f"{tree}  (a link; nothing under it is read)")
        continue
    if not os.path.isdir(top):
        continue
    for cur, dirs, files in os.walk(top, followlinks=False):
        for n in dirs + files:
            full = os.path.join(cur, n)
            if os.path.islink(full):
                links.append(f"{os.path.relpath(full, root)}  (-> {os.readlink(full)})")
for rel in (".claude", ".autonomous-team") + ROOT_FILES:
    full = os.path.join(root, rel)
    if os.path.islink(full):
        links.append(f"{rel}  (-> {os.readlink(full)})")
section("links (the engine will not read or write through these)", sorted(set(links)))

# 4. marker and root-file problems
problems = []
if engine_ok:
    sys.path.insert(0, os.path.join(engine, "loop-bootstrap"))
    import root_files
    for rel in ROOT_FILES:
        path = os.path.join(root, rel)
        try:
            root_files.path_check(root, [rel])
            if rel == "CLAUDE.md":
                root_files.block_check(path, *TL)
                root_files.block_check(path, *TL2)
            elif rel == ".gitignore":
                root_files.block_check(path, *GI)
            elif rel == ".mcp.json":
                root_files.mcp_check(path)
            elif rel == ".claude/settings.json":
                root_files.json_check(path)
            elif os.path.lexists(path) and not os.path.isfile(path):
                problems.append(f"{rel}: not a regular file")
        except root_files.Refused as exc:
            if os.path.islink(path) or "symbolic link" in str(exc):
                continue   # already listed under links
            problems.append(str(exc))
section("markers and root files (bootstrap would refuse these)", problems)

for reason, what in not_run:
    print(f"not checked (reason={reason}): {what}", file=sys.stderr)
print("read-only: nothing in the repo or the engine checkout was written.")
if findings:
    sys.exit(10)
sys.exit(20 if not_run else 0)
DOCTOR_PY
