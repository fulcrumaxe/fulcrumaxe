#!/usr/bin/env bash
# scripts/uninstall-engine.sh -- take the engine out of a repo, and only the engine.
#
# Reads .autonomous-team/engine-files.json (written by loop-bootstrap/bootstrap.sh).
# That file lives in the repo, so it is NOT trusted to say what may be deleted:
# a repo can carry a manifest somebody else wrote. A file is removed only when
# ALL of these hold:
#
#   1. its path is inside a payload tree the engine installs into (fx_engine/,
#      scripts/, hooks/, schemas/, .claude/agents/, .claude/commands/, the memory folder),
#      or is one of the three single files the install writes from a template
#      (requirements.txt, requirements-fulcrumaxe.txt, templates/jsonl-rotation.json),
#      and is not on the hard denylist (CLAUDE.md, .gitignore, .mcp.json,
#      .claude/settings*.json, .git/**, .autonomous-team/**);
#   2. the engine checkout named by --engine-root has the file the manifest says
#      it came from (`source`) with the recorded `source_sha256` -- a hash the
#      ENGINE knows, not one the manifest made up. A template file must equal the
#      engine's template byte for byte;
#   3. the installed file is that engine file: byte-identical, or different only
#      on lines where the engine's copy names the engine's own repo (the install
#      rewrites those), the same line count otherwise;
#   4. its hash still equals the `sha256` recorded at install (nobody edited it),
#      checked again on the open file immediately before it is removed, and the
#      name must still be that same file (inode and device) when it is unlinked.
#      That narrows the window between the check and the removal to the unlink
#      call itself; it cannot close it against a process running as the same user;
#   5. every directory above it is a real directory, not a symlink; the removal
#      itself walks those directories without following a link.
#
# A pipe, socket or device node at a listed path is opened without blocking, found
# not to be a regular file, and kept.
#
# Merged files are not deleted; the engine's part is taken out of them:
#   CLAUDE.md, .gitignore   the section between the engine's marker lines, when it
#                           is still what the engine wrote. Your text is kept
#                           byte for byte. An edited section, a missing, doubled
#                           or misordered marker, or a link: the file is kept, named.
#   .claude/settings.json   only the hook entries the install added (the sandbox
#                           hook on Bash/Edit/Write and the SubagentStop adapter,
#                           matched by the whole hook object, type and command only, and the
#                           matcher, so a hook you customised stays; an exact copy you
#                           made yourself cannot be told from the install's and goes with
#                           it); your other
#                           keys keep their order and the file's indent.
#   .mcp.json               only the browser server the engine added (browser checks)
#                           is taken out, and only while unchanged.
# .autonomous-team/ (state, config, backups) is otherwise untouched. Files the install
# replaced under --adopt were saved in .autonomous-team/adopted-originals/<run>/;
# the report prints the command that puts each run back.
#
# Everything else stays and is named in the report, with the reason. Without a
# usable manifest, or without a real engine checkout, nothing is removed.
#
# Every write goes through a unique O_EXCL temp file in the target's own
# directory and a rename; no environment variable changes any of these checks.
#
# Directories: an emptied directory is removed only when the engine's own tree has
# a directory of that name (or it is the folder of a template file or of the
# memory files above); any
# other directory is left alone.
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
import errno, hashlib, json, os, re, secrets, stat, sys

root = os.path.realpath(sys.argv[1])
engine = os.path.realpath(sys.argv[2])
apply_flag = sys.argv[3] == "true"
# The root is passed to every helper below; a variable in the environment cannot move it.
os.environ.pop("FX_TARGET_ROOT", None)
MANIFEST = ".autonomous-team/engine-files.json"
mf_path = os.path.join(root, MANIFEST)

TREES = ("fx_engine/", "scripts/", "hooks/", "schemas/", ".claude/agents/", ".claude/commands/")
MEMORY_RE = re.compile(r"^\.claude/projects/-[^/]+/memory/[^/]+\.md$")
MEMORY_DIR_RE = re.compile(r"^\.claude/projects/-[^/]+(/memory)?$")
# The seed files the engine ships (they are seeded into the user's own Claude project
# memory, which is outside the repo and never touched here).
SEED_RE = re.compile(r"^templates/memory-seed(/[^/]+\.md)?$")
DENY_EXACT = {"CLAUDE.md", ".gitignore", ".mcp.json", ".claude/settings.json", ".claude/settings.local.json"}
DENY_PREFIX = (".git/", ".autonomous-team/")
# Single files the install writes from a template: path -> template in the engine checkout.
TEMPLATE_FILES = {
    "requirements.txt": "loop-bootstrap/templates/requirements.txt.template",
    "requirements-fulcrumaxe.txt": "loop-bootstrap/templates/requirements.txt.template",
    "templates/jsonl-rotation.json": "loop-bootstrap/templates-extra/jsonl-rotation.json",
}
# The engine's own names, built from pieces so this file never carries the literals the
# install's identity check looks for in an adopter's tree.
TOKENS = ("autonomous-" + "agent-7", "autonomous-" + "forever", "fulcrum" + "axe")
HEX = re.compile(r"[0-9a-f]{64}")
TL_START, TL_END = "<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->", "<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->"
GI_START, GI_END = "# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>", "# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<"
# The hook entries the install adds: (event, matcher, exact command).
HOOK_ENTRIES = (
    ("PreToolUse", "Bash", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "Edit", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "Write", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("SubagentStop", ".*", 'bash "$CLAUDE_PROJECT_DIR/scripts/subagent-stop-hook.sh"'),
    ("SubagentStop", ".*", 'python3 "$CLAUDE_PROJECT_DIR/hooks/discussion_outbox_stop.py"'),
    ("PreToolUse", "Agent", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "EnterWorktree", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
)


def cannot(reason, msg):
    print(f"cannot proceed (reason={reason}): {msg}. Nothing was removed.", file=sys.stderr)
    sys.exit(20)


if not (os.path.isfile(os.path.join(engine, "loop-bootstrap", "bootstrap.sh"))
        and os.path.isfile(os.path.join(engine, "loop-bootstrap", "root_files.py"))
        and os.path.isfile(os.path.join(engine, "engine", "manifest.json"))):
    cannot("engine_root_invalid", f"{engine} does not look like an engine checkout (no loop-bootstrap/bootstrap.sh, loop-bootstrap/root_files.py and engine/manifest.json)")
for _d in (".autonomous-team",):
    if os.path.islink(os.path.join(root, _d)):
        cannot("manifest_path_unsafe", f"{_d} is a symbolic link, so the manifest is not read or rewritten through it")
if not os.path.lexists(mf_path):
    cannot("manifest_missing", f"{MANIFEST} is not in this repo, so the engine's files cannot be told from yours")

sys.dont_write_bytecode = True   # importing must not write into the engine checkout
sys.path.insert(0, os.path.join(engine, "loop-bootstrap"))
import root_files  # the engine's own helper: marker rules and the safe write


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
    return rel.startswith(TREES) or rel in TEMPLATE_FILES or bool(MEMORY_RE.match(rel)) or bool(SEED_RE.match(rel))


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


def real_parents(rel):
    """Every directory above rel, under root, is a real directory (no symlink)."""
    return real_parents_in(root, rel)


def read_nofollow(path):
    """Bytes of a regular file opened without following a final symlink, or None."""
    try:
        # O_NONBLOCK: a pipe planted at a listed path must not hang the open; it fails the regular-file check below.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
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
    if not plain_rel(src) or not real_parents_in(engine, src):
        return None
    return read_nofollow(os.path.join(engine, src))


def same_but_identity(installed, source):
    """Same bytes, or the same line count with every differing line one where the
    engine's copy names the engine's own repo (what the install rewrites)."""
    if installed == source:
        return True
    a, b = installed.split(b"\n"), source.split(b"\n")
    if len(a) != len(b):
        return False
    return all(x == y or any(t.encode() in y for t in TOKENS) for x, y in zip(a, b))


# --- removal that never follows a link --------------------------------------

def open_dir_chain(parts):
    """fd of root/parts..., each step opened O_NOFOLLOW|O_DIRECTORY, or None."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    for part in parts:
        try:
            nfd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        except OSError:
            os.close(fd)
            return None
        os.close(fd)
        fd = nfd
    return fd


def delete_verified(rel, want_sha):
    """Remove rel only if it is a regular file, reached without a link, whose bytes hash to want_sha."""
    parts = rel.split("/")
    dfd = open_dir_chain(parts[:-1])
    if dfd is None:
        return False
    try:
        try:
            ffd = os.open(parts[-1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=dfd)
        except OSError:
            return False
        try:
            fst = os.fstat(ffd)
            if not stat.S_ISREG(fst.st_mode):
                return False
            with os.fdopen(os.dup(ffd), "rb") as f:
                data = f.read()
            if sha(data) != want_sha:
                return False
            # The name must still be the file just read (same inode and device) when it is unlinked.
            lst = os.stat(parts[-1], dir_fd=dfd, follow_symlinks=False)
            if (lst.st_ino, lst.st_dev) != (fst.st_ino, fst.st_dev) or not stat.S_ISREG(lst.st_mode):
                return False
        finally:
            os.close(ffd)
        os.unlink(parts[-1], dir_fd=dfd)
        return True
    finally:
        os.close(dfd)


def rmdir_empty(reld):
    parts = reld.split("/")
    pfd = open_dir_chain(parts[:-1])
    if pfd is None:
        return False
    try:
        os.rmdir(parts[-1], dir_fd=pfd)
        return True
    except OSError:
        return False
    finally:
        os.close(pfd)


# --- classify the manifest's files -----------------------------------------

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
    if rel in TEMPLATE_FILES:
        tpl = engine_file(TEMPLATE_FILES[rel])
        ok = tpl is not None and data == tpl
    else:
        src_bytes = engine_file(e["source"]) if e["source"] else None
        ok = src_bytes is not None and sha(src_bytes) == e["source_sha256"] and same_but_identity(data, src_bytes)
    (remove if ok else unverified).append(rel)

# --- merged files: take the engine's part out --------------------------------

root_report = []   # (kept-or-done, text)


def section_plan(rel, start, end, engine_src):
    path = os.path.join(root, rel)
    want = engine_file(engine_src)
    if want is None:
        return ("kept", f"{rel}: this engine checkout has no {engine_src} to compare the section with")
    accept = lambda sec: same_but_identity(sec.rstrip("\n").encode(), want.rstrip(b"\n"))
    try:
        res = root_files.block_remove(path, start, end, accept, root=root, apply=False)
    except root_files.Refused as exc:
        return ("kept", str(exc))
    if res == "removed":
        return ("do", rel, start, end, accept)
    if res == "edited":
        return ("kept", f"{rel}: the engine's section has been edited (or is from another engine version); remove it by hand between its marker lines")
    return ("none", f"{rel}: no engine section")


def strip_settings(apply):
    """Return (new_text or None, how many entries it takes out, note)."""
    rel = ".claude/settings.json"
    path = os.path.join(root, rel)
    try:
        text = root_files._read(path, root=root)
    except root_files.Refused as exc:
        return None, 0, str(exc)
    if text is None:
        return None, 0, ""
    try:
        data = json.loads(text)
    except (ValueError, RecursionError):
        return None, 0, f"{rel}: not valid JSON, left untouched"
    hooks = data.get("hooks") if isinstance(data, dict) else None
    if not isinstance(hooks, dict):
        return None, 0, ""
    n = 0
    for event in {h[0] for h in HOOK_ENTRIES}:
        arr = hooks.get(event)
        if not isinstance(arr, list):
            continue
        out = []
        for ent in arr:
            if isinstance(ent, dict) and isinstance(ent.get("hooks"), list):
                ours = {c for ev, m, c in HOOK_ENTRIES if ev == event and m == ent.get("matcher")}
                # Only a hook object exactly as the install writes it; one with extra keys (a timeout, say) is the user's.
                kept = [h for h in ent["hooks"] if not (isinstance(h, dict) and h in [{"type": "command", "command": c} for c in ours])]
                if len(kept) != len(ent["hooks"]):
                    n += len(ent["hooks"]) - len(kept)
                    if not kept and set(ent) <= {"matcher", "hooks"}:
                        continue
                    ent = dict(ent)
                    ent["hooks"] = kept
            out.append(ent)
        if len(out) != len(arr):
            if out:
                hooks[event] = out
            else:
                del hooks[event]
        elif out != arr:
            hooks[event] = out
    if n and not hooks:
        del data["hooks"]
    return (root_files.dump_json_like(text, data) if n else None), n, ""


plans = [
    section_plan("CLAUDE.md", TL_START, TL_END, "loop-bootstrap/team-lead-protocol.md"),
    section_plan(".gitignore", GI_START, GI_END, "loop-bootstrap/templates/.gitignore.template"),
]
settings_text, settings_n, settings_note = strip_settings(False)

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
        print(f"  kept (not removable; a link, a pipe, a socket or otherwise not a plain file, or behind a link): {rel}")
if gone:
    print(f"{len(gone)} listed file(s) were already gone")
for pl in plans:
    if pl[0] == "do":
        print(f"{'taking' if apply_flag else 'would take'} the engine's section out of {pl[1]} (your text stays)")
    elif pl[0] == "kept":
        print(f"  kept (merged file): {pl[1]}")
if settings_n:
    print(f"{'taking' if apply_flag else 'would take'} {settings_n} engine hook entr{'y' if settings_n == 1 else 'ies'} out of .claude/settings.json (your other settings stay)")
elif settings_note:
    print(f"  kept (merged file): {settings_note}")
import subprocess
sys.stdout.flush()
# The browser server is the one thing the engine may have put in .mcp.json; it
# comes out only while it is exactly as the engine wrote it.
helper = os.path.join(engine, "scripts/lib/browser_check.py")
if os.path.isfile(helper):
    subprocess.run([sys.executable, "-I", helper, "remove", root] + ([] if apply_flag else ["--dry-run"]))
    sys.stdout.flush()
print("not touched: anything else in .mcp.json, .autonomous-team/ (state, config, backups)")
saved = os.path.join(root, ".autonomous-team/adopted-originals")
# One folder per run; the .gitignore beside them is not a run.
backups = sorted(d for d in (os.listdir(saved) if os.path.isdir(saved) else [])
                 if re.fullmatch(r"[0-9A-Za-z._-]+", d) and os.path.isdir(os.path.join(saved, d)))
if backups:
    print("files the install replaced were saved before it did; to put a run's originals back:")
    for d in backups:
        print(f"  cp -a .autonomous-team/adopted-originals/{d}/. .")

if not apply_flag:
    print("preview only -- nothing was written. Run again with --apply to remove the files listed above.")
    sys.exit(10)

# --- apply ------------------------------------------------------------------

by_path = {e["path"]: e for e in entries}
removed = []
for rel in remove:
    # Checked again on the file as it is right now, through directories opened without following links.
    if not delete_verified(rel, by_path[rel]["sha256"]):
        print(f"  kept (changed while running): {rel}")
        continue
    removed.append(rel)
    reld = os.path.dirname(rel)
    while reld:
        if not (os.path.isdir(os.path.join(engine, reld)) or rel in TEMPLATE_FILES or MEMORY_DIR_RE.match(reld) or SEED_RE.match(reld)):
            break   # a directory the engine does not ship is not ours to remove
        if not rmdir_empty(reld):
            break
        reld = os.path.dirname(reld)

for pl in plans:
    if pl[0] != "do":
        continue
    _, rel, start, end, accept = pl
    try:
        res = root_files.block_remove(os.path.join(root, rel), start, end, accept, root=root, apply=True)
        print(f"  {rel}: engine section {res}")
    except root_files.Refused as exc:
        print(f"  kept (merged file): {rel}: {exc}")
if settings_n:
    text2, n2, note2 = strip_settings(True)
    if text2 is not None:
        try:
            root_files._write(os.path.join(root, ".claude/settings.json"), text2, root)
            print(f"  .claude/settings.json: {n2} engine hook entr{'y' if n2 == 1 else 'ies'} removed")
        except root_files.Refused as exc:
            print(f"  kept (merged file): .claude/settings.json: {exc}")

gone_set = set(removed)
keep = [e for e in entries if e["path"] not in gone_set]
if keep:
    out = {"schema": 1, "engine_commit": doc.get("engine_commit"), "files": [e["raw"] for e in sorted(keep, key=lambda e: e["path"])]}
    # Written through the same link-refusing directory chain as the deletes: a unique O_EXCL temp
    # in .autonomous-team, then a rename inside that directory's fd.
    mfd = open_dir_chain([".autonomous-team"])
    if mfd is None:
        print("  kept: .autonomous-team/engine-files.json (the folder is no longer a plain directory)")
    else:
        tmp = ".engine-files." + secrets.token_hex(8) + ".tmp"
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=mfd)
            with os.fdopen(fd, "w") as f:
                json.dump(out, f, indent=1)
                f.write("\n")
                f.flush()
                os.fsync(f.fileno())
            os.rename(tmp, "engine-files.json", src_dir_fd=mfd, dst_dir_fd=mfd)
        except BaseException:
            try:
                os.unlink(tmp, dir_fd=mfd)
            except OSError:
                pass
            raise
        finally:
            os.close(mfd)
else:
    mfd = open_dir_chain([".autonomous-team"])
    if mfd is not None:
        try:
            os.unlink("engine-files.json", dir_fd=mfd)
        finally:
            os.close(mfd)
print(f"removed {len(removed)} file(s).")
UNINSTALL_PY
