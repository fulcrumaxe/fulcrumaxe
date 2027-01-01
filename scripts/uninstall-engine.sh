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
# Layout 2 (.fulcrumaxe/engine/) is the engine's own folder: a file there that still
# has the hash recorded at install is removed (conditions 4 and 5 only); one you
# edited is moved to .autonomous-team/uninstall-saved/<time>/ and named. Files the
# install did not put there stay and are named. A hook that does nothing but run a
# file that is going is taken out of .claude/settings.json and settings.local.json,
# whatever its matcher or timeout, printed in full, after a copy of the file is
# saved in .autonomous-team/uninstall-saved/, which git ignores; every other byte
# of the file stays. A command of yours that names the engine folder stops the run
# before anything is removed. If a settings file cannot be handled safely (a link, bad JSON,
# read-only, a command of yours that names the engine folder) or a folder is
# read-only, nothing is removed and the message says what to change.
# A run stopped halfway can be started again. A script of your own that calls an
# engine file is not noticed: look for those yourself.
#
# Merged files are not deleted; the engine's part is taken out of them:
#   CLAUDE.md, .gitignore   the section between the engine's marker lines, when it
#                           is still what the engine wrote. Your text is kept
#                           byte for byte. An edited section, a missing, doubled
#                           or misordered marker, or a link: the file is kept, named.
#   .claude/settings.json   only the hook entries the install added (the sandbox
#                           hook on Bash/Edit/Write and the SubagentStop adapter)
#                           and hooks that only run an engine file; every other
#                           byte of the file stays.
# A merged file the install itself created goes when nothing of yours is in it: it
# is moved to .autonomous-team/uninstall-saved/<time>/emptied/, not deleted.
# After a two-repository coldstart the backlog in epics/ stays: it is yours.
#   .mcp.json               only the browser server the engine added (browser checks)
#                           is taken out, and only while unchanged.
# This project's snapshot timer is stopped and its systemd user units are removed;
# another project's timer is left alone.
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
  # The project this engine was installed into: not the engine's own folder.
  # shellcheck source=scripts/lib/project-root.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lib/project-root.sh" || exit 1
  ROOT="$(fx_own_project_root)"
fi
[[ -d "$ROOT" ]] || { echo "ERROR: --repo-root is not a directory: $ROOT" >&2; exit 2; }
if [[ -z "$ENGINE" ]]; then
  echo "cannot proceed (reason=engine_root_missing): pass --engine-root DIR, a checkout of the engine this repo was installed from. Nothing was removed." >&2
  exit 20
fi
[[ -d "$ENGINE" ]] || { echo "ERROR: --engine-root is not a directory: $ENGINE" >&2; exit 2; }

python3 - "$ROOT" "$ENGINE" "$APPLY" <<'UNINSTALL_PY'
import errno, hashlib, json, os, re, secrets, stat, subprocess, sys, time

root = os.path.realpath(sys.argv[1])
engine = os.path.realpath(sys.argv[2])
apply_flag = sys.argv[3] == "true"
# The root is passed to every helper below; a variable in the environment cannot move it.
os.environ.pop("FX_TARGET_ROOT", None)
MANIFEST = ".autonomous-team/engine-files.json"
mf_path = os.path.join(root, MANIFEST)

# Layout 2: the whole of this folder is the engine's (see docs of bootstrap.sh).
ENGINE_DIR = ".fulcrumaxe/engine/"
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
V2_START, V2_END = "<!-- FULCRUMAXE:BEGIN v2 -->", "<!-- FULCRUMAXE:END -->"   # layout 2
GI_START, GI_END = "# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>", "# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<"
# The hook entries the install adds: (event, matcher, exact command).
HOOK_ENTRIES = (
    ("PreToolUse", "Bash", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "Edit", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "Write", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
    ("PreToolUse", "NotebookEdit", 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'),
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
    return rel.startswith((ENGINE_DIR,) + TREES) or rel in TEMPLATE_FILES or bool(MEMORY_RE.match(rel)) or bool(SEED_RE.match(rel))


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


def as_installed(source):
    """The engine's copy as a layout 2 install writes a card or command: the same
    function the installer uses (loop-bootstrap/card_paths.py)."""
    try:
        sys.path.insert(0, engine)
        from fx_engine.engine_text import installed_paths
        return installed_paths(source.decode("utf-8"), engine, ENGINE_DIR.rstrip("/")).encode("utf-8")
    except (ImportError, UnicodeError):
        return source
    finally:
        sys.path.remove(engine)


def same_but_identity(installed, source, rendered=None):
    """Same bytes as rendered (by default the engine's copy), or the same line count
    with every differing line one where the engine's copy names the engine's own repo
    (what the install rewrites)."""
    rendered = source if rendered is None else rendered
    if installed == rendered:
        return True
    a, b, c = installed.split(b"\n"), rendered.split(b"\n"), source.split(b"\n")
    if not len(a) == len(b) == len(c):
        return False
    return all(x == y or any(t.encode() in s for t in TOKENS) for x, y, s in zip(a, b, c))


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
    if rel.startswith(ENGINE_DIR):
        # The whole folder is the engine's, so "unchanged since the install" is enough;
        # several files there are rewritten on the way in and match no source byte for byte.
        ok = True
    elif rel in TEMPLATE_FILES:
        tpl = engine_file(TEMPLATE_FILES[rel])
        ok = tpl is not None and data == tpl
    else:
        src_bytes = engine_file(e["source"]) if e["source"] else None
        ok = src_bytes is not None and sha(src_bytes) == e["source_sha256"]
        if ok:
            layout2 = rel.startswith((".claude/agents/fx-", ".claude/commands/fx-"))
            ok = same_but_identity(data, src_bytes, as_installed(src_bytes) if layout2 else None)
    (remove if ok else unverified).append(rel)

# Layout 2 gives the engine a folder of its own. A file there that was edited is
# moved out of it, so the folder can go and nothing is lost.
SAVED_ROOT = ".autonomous-team/uninstall-saved"
SAVED = SAVED_ROOT + "/" + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "-" + secrets.token_hex(2)
aside = {rel for rel in changed if rel.startswith(ENGINE_DIR)}
# Everything that will not be there afterwards, including what a run that was
# stopped halfway already took.
leaving = set(remove) | aside | {rel for rel in gone if in_scope(rel)}


def not_installed():
    """Files under the engine folder that no manifest entry names (links are listed, never entered)."""
    if not real_parents(ENGINE_DIR + "x"):
        return []
    listed = {e["path"] for e in entries}
    found = []
    for base, dirs, files in os.walk(os.path.join(root, ENGINE_DIR)):
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        for name in files + [d for d in dirs if os.path.islink(os.path.join(base, d))]:
            rel = os.path.relpath(os.path.join(base, name), root)
            if rel not in listed:
                found.append(rel)
    return sorted(found)


def saved_dir(rel):
    """fd of the folder that will hold SAVED/rel, made without following a link."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    for part in (SAVED + "/" + rel).split("/")[:-1]:
        try:
            os.mkdir(part, dir_fd=fd)
        except FileExistsError:
            pass
        nfd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        os.close(fd)
        fd = nfd
    return fd


def ignore_saved():
    """Everything saved may hold secrets: a .gitignore of the folder's own keeps it
    out of git, whatever the project's rules are."""
    fd = saved_dir("x")
    top = open_dir_chain(SAVED_ROOT.split("/"))
    os.close(fd)
    try:
        try:
            made = os.open(".gitignore", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=top)
        except FileExistsError:
            pass   # looked at with the other blockers: it is the one line already
        else:
            with os.fdopen(made, "w") as f:
                f.write("*\n")
    finally:
        os.close(top)


def save_aside(rel, under=""):
    """Move rel to SAVED/<under>rel without following a link on either side."""
    src = open_dir_chain(rel.split("/")[:-1])
    if src is None:
        return False
    dst = None
    try:
        dst = saved_dir(under + rel)
        name = rel.rsplit("/", 1)[-1]
        os.rename(name, name, src_dir_fd=src, dst_dir_fd=dst)
        return True
    except OSError as exc:
        print(f"  kept (could not be saved aside: {exc.strerror}): {rel}")
        return False
    finally:
        os.close(src)
        if dst is not None:
            os.close(dst)


def tidy(rel):
    """After rel has gone: its compiled copy, then the folders that are now empty."""
    if rel.endswith(".py"):
        d, name = os.path.split(rel)
        cache = os.path.join(d, "__pycache__")
        cfd = open_dir_chain(cache.split("/"))
        if cfd is not None:
            for c in os.listdir(cfd):
                if c.startswith(name[:-3] + ".cpython-") and c.endswith(".pyc"):
                    os.unlink(c, dir_fd=cfd)
            os.close(cfd)
            rmdir_empty(cache)
    reld = os.path.dirname(rel)
    while reld:
        if not ((reld + "/").startswith(ENGINE_DIR) or reld == ".fulcrumaxe"
                or os.path.isdir(os.path.join(engine, reld)) or rel in TEMPLATE_FILES or MEMORY_DIR_RE.match(reld) or SEED_RE.match(reld)):
            break   # a directory the engine does not ship is not ours to remove
        if not rmdir_empty(reld):
            break
        reld = os.path.dirname(reld)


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


# $CLAUDE_PROJECT_DIR/x, or the project's own path written out.
ONE_CALL = re.compile(r'(?:python3|bash) "?(?:\$\{?CLAUDE_PROJECT_DIR\}?|' + re.escape(root) + r')/([^"\s;|&<>$`]+)"?')
# Every file the install put in the engine folder. A hook that only runs one of them is
# the engine's, also when the file itself stays (replaced by a link, say).
ENGINE_FILES = {e["path"] for e in entries if e["path"].startswith(ENGINE_DIR)}


def only_calls_removed(hook):
    """A hook that does nothing but run one file this uninstall takes away, whatever
    its matcher or timeout. It could only fail afterwards, and a failing hook
    refuses the tool call."""
    if not (isinstance(hook, dict) and hook.get("type") == "command" and isinstance(hook.get("command"), str)):
        return False
    m = ONE_CALL.fullmatch(hook["command"])
    return bool(m) and (m.group(1) in leaving or m.group(1) in ENGINE_FILES)


def mentions_leaving(text):
    """Whether a command (or a file's text) names a file that is going. Layout 1 has no
    folder name of the engine's own, so whatever comes before the path counts, and so
    does changing into its folder first: one stop too many is better than a hook to a
    missing file."""
    # "$D/hooks"/x.py is $D/hooks/x.py, and a//b and a/./b are a/b
    text = re.sub(r"/(?:\.?/)+", "/", text.replace('"', "").replace("'", ""))

    def named(word):
        return word in text and re.search(r"(?<![\w.-])" + re.escape(word) + r"(?![\w.-])", text)

    moves = re.search(r"(?<![\w.-])(?:(?:cd|pushd)\s|-C|--chdir)", text)   # env -C too
    for rel in leaving:
        if named(rel):
            return True
        parts = rel.split("/")
        if moves and any(named("/".join(parts[:i])) and named("/".join(parts[i:])) for i in range(1, len(parts))):
            return True
    return False


def names_engine(text):
    """A file that is going, or the engine folder itself in any spelling."""
    return mentions_leaving(text) or (bool(ENGINE_FILES) and ".fulcrumaxe" in text)


def commands_in(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "command" and isinstance(value, str):
                yield value
            else:
                yield from commands_in(value)
    elif isinstance(node, list):
        for value in node:
            yield from commands_in(value)


def cut(text, drop):
    """JSON text without the members at the paths in drop. Every other byte stays."""
    decoder, space = json.JSONDecoder(), re.compile(r"[ \t\r\n]*")

    def value(i, path):
        """(the new text of the value at i, where the old one ends)"""
        if text[i] not in "{[":
            end = decoder.raw_decode(text, i)[1]
            return text[i:end], end
        close = "}" if text[i] == "{" else "]"
        j, parts = space.match(text, i + 1).end(), []   # (start, end, new text or None)
        while text[j] != close:
            start, key = j, len(parts)
            if close == "}":
                key, j = decoder.raw_decode(text, j)
                j = space.match(text, space.match(text, j).end() + 1).end()   # past the colon
            new, end = value(j, path + (key,))
            parts.append((start, end, None if path + (key,) in drop else text[start:j] + new))
            j = space.match(text, end).end()
            if text[j] == ",":
                j = space.match(text, j + 1).end()
        end = j + 1
        if not parts:
            return text[i:end], end
        kept = [n for n, part in enumerate(parts) if part[2] is not None]
        if not kept:
            return text[i] + close, end
        out = text[i:parts[0][0]]
        for n in kept:
            out += parts[n][2]
            if n != kept[-1]:
                out += text[parts[n][1]:parts[n + 1][0]]   # the comma and layout after it
        return out + text[parts[-1][1]:end], end

    start = space.match(text).end()
    new, end = value(start, ())
    return text[:start] + new + text[end:]


def strip_settings(rel):
    """Return (new_text or None, [(event, matcher, hook) taken out], why uninstall
    must not start, or None)."""
    path = os.path.join(root, rel)
    if not os.path.lexists(path):
        return None, [], None
    link = os.path.islink(path)
    try:
        if link:
            raise root_files.Refused(f"{rel} is a symbolic link")
        text = root_files._read(path, root=root)
    except root_files.Refused as exc:
        # Never written through a link; it only stops the run if it runs engine files.
        try:
            # O_NONBLOCK: a pipe here, or a link to one, must not hang the open.
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), "rb") as f:
                seen = f.read(1 << 20).decode("utf-8", "replace") if stat.S_ISREG(os.fstat(f.fileno()).st_mode) else None
        except FileNotFoundError:
            return None, [], None
        except OSError:
            seen = None
        if seen is not None and not names_engine(seen.replace("\\/", "/").replace('\\"', '"')):
            return None, [], None
        return None, [], (f"{exc}, so it is not rewritten, and it runs engine files. "
                          "Take the hooks that run engine files out of it yourself, then run this again")
    if not text:   # no file, or an empty one: nothing in it
        return None, [], None
    try:
        data = json.loads(text)
    except (ValueError, RecursionError):
        return None, [], f"{rel} is not valid JSON. Fix it, then run this again"
    hooks = data.get("hooks") if isinstance(data, dict) else None
    if not isinstance(hooks, dict):
        hooks = {}
    taken, drop = [], set()
    for event in sorted(hooks):
        arr = hooks.get(event)
        if not isinstance(arr, list):
            continue
        out = []
        for i, ent in enumerate(arr):
            if isinstance(ent, dict) and isinstance(ent.get("hooks"), list):
                ours = {c for ev, m, c in HOOK_ENTRIES if ev == event and m == ent.get("matcher")}
                # A hook object exactly as the install writes it, or one that only runs a file that is going.
                kept = []
                gone_here = []
                for j, h in enumerate(ent["hooks"]):
                    if (isinstance(h, dict) and h in [{"type": "command", "command": c} for c in ours]) or only_calls_removed(h):
                        taken.append((event, ent.get("matcher"), h))
                        gone_here.append(("hooks", event, i, "hooks", j))
                    else:
                        kept.append(h)
                if len(kept) != len(ent["hooks"]):
                    if not kept and set(ent) <= {"matcher", "hooks"}:
                        drop.add(("hooks", event, i))
                        continue
                    drop.update(gone_here)
                    ent = dict(ent)
                    ent["hooks"] = kept
            out.append(ent)
        if len(out) != len(arr):
            if out:
                hooks[event] = out
            else:
                del hooks[event]
                drop.add(("hooks", event))
        elif out != arr:
            hooks[event] = out
    if taken and not hooks:
        del data["hooks"]
        drop.add(("hooks",))
    wrapped = [c for c in commands_in(data) if names_engine(c)]
    if wrapped:
        return None, taken, (f"{rel} names the engine folder inside a command of your own, which would fail once the engine is gone. "
                             "Change or remove it, then run this again: " + "; ".join(wrapped))
    if taken and not (os.access(path, os.W_OK) and os.access(os.path.dirname(path), os.W_OK)):
        return None, taken, f"{rel} cannot be written. Make it and its folder writable, then run this again"
    if not taken:
        return None, taken, None
    new = cut(text, drop)
    if json.loads(new) != data:   # a key written twice, say
        return None, taken, f"the engine's hooks cannot be cut out of {rel} exactly. Remove them yourself, then run this again"
    return new, taken, None


def own_hooks(rel):
    """How many hooks in rel are not the engine's."""
    try:
        hooks = json.loads(read_nofollow(os.path.join(root, rel)))["hooks"]
        total = sum(len(ent["hooks"]) for arr in hooks.values() for ent in arr)
    except (TypeError, ValueError, KeyError, AttributeError, RecursionError):
        return 0
    return total


def state_folder():
    try:
        value = json.loads(read_nofollow(os.path.join(root, ".autonomous-team/project.json")))["state_dir"]
        return value if isinstance(value, str) and value else None
    except (TypeError, ValueError, KeyError):
        return None


# Written as [{"path":, "sha256":}]; older installs wrote {path: sha256}.
CREATED = doc.get("created")
if isinstance(CREATED, list):
    CREATED = {r["path"]: r.get("sha256") for r in CREATED if isinstance(r, dict) and isinstance(r.get("path"), str)}
elif not isinstance(CREATED, dict):
    CREATED = {}
LOCAL = ".claude/settings.local.json"


def claude_stub():
    """The CLAUDE.md the install writes when the project has none, read from the installer."""
    text = (engine_file("loop-bootstrap/bootstrap.sh") or b"").decode("utf-8", "replace")
    found = re.search(r"<< 'CLAUDE_STUB'\n(.*?)\nCLAUDE_STUB\n", text, re.DOTALL)
    return found.group(1).strip() if found else ""


def empty_of_yours(rel, text):
    """Whether what is left of a merged file may go: nothing in it (or CLAUDE.md as the
    install first wrote it), and the install made it (the local settings: it held only
    the engine's hooks)."""
    if text is None or (rel != LOCAL and rel not in CREATED):
        return False
    if rel.endswith(".json"):
        try:
            return json.loads(text) == {}
        except ValueError:
            return False
    return not text.strip() or (rel == "CLAUDE.md" and text.strip() == claude_stub())


def hidden_leftovers():
    """Files the engine's .gitignore lines hide and this run leaves behind."""
    names = (".autonomous-team/state.db", ".autonomous-team/stats.duckdb", "stats.duckdb",
             ".autonomous-team/audit.jsonl", ".venv", ENGINE_DIR + ".venv", LOCAL)
    going = [rel for rel, text, _, _ in settings if rel == LOCAL and empty_of_yours(rel, text)]
    return [n for n in names if n not in going and os.path.lexists(os.path.join(root, n))]


def one_line(event, matcher, hook):
    return f"{event} {json.dumps(matcher)}: {json.dumps(hook)}"


plans = [
    section_plan("CLAUDE.md", TL_START, TL_END, "loop-bootstrap/team-lead-protocol.md"),
    section_plan("CLAUDE.md", V2_START, V2_END, "loop-bootstrap/claude-section-layout2.md"),
    section_plan(".gitignore", GI_START, GI_END, "loop-bootstrap/templates/.gitignore.template"),
]
SETTINGS = (".claude/settings.json", ".claude/settings.local.json")
settings = [(rel,) + strip_settings(rel) for rel in SETTINGS]
strays = not_installed()
# Keep the ignore lines while something they hide stays: without them it is one "git add" from a commit.
hidden = hidden_leftovers()
if hidden:
    plans = [("kept", f".gitignore: the engine's section stays, because it hides {', '.join(hidden)}; delete those or ignore them yourself, then the section")
             if pl[0] == "do" and pl[1] == ".gitignore" else pl for pl in plans]

# Everything that could stop the run halfway is looked at before anything changes.
blockers = [why for _, _, _, why in settings if why]
folders = {os.path.dirname(rel) for rel in remove + sorted(aside)} | {""}
folders |= {".autonomous-team"}
ignore = os.path.join(root, SAVED_ROOT, ".gitignore")
kept_copies = os.path.join(root, SAVED_ROOT)
if os.path.islink(kept_copies) or (os.path.lexists(kept_copies) and not os.path.isdir(kept_copies)):
    blockers.append(f"{SAVED_ROOT} is not a folder. Move it away, then run this again")
elif os.path.isdir(kept_copies) and not os.access(kept_copies, os.R_OK | os.W_OK | os.X_OK):
    blockers.append(f"{SAVED_ROOT} cannot be written to. Make it writable, then run this again")
elif os.path.lexists(ignore) and read_nofollow(ignore) != b"*\n":
    blockers.append(f"{SAVED_ROOT}/.gitignore is not the one line '*'. Move the folder away, then run this again")
for folder in sorted(folders):
    path = os.path.join(root, folder)
    if os.path.isdir(path) and not os.access(path, os.W_OK | os.X_OK):
        blockers.append(f"{folder or 'the project folder'} is read-only. Make it writable, then run this again")

print(f"{'removing' if apply_flag else 'would remove'} {len(remove)} file(s) the engine installed and nobody changed")
for rel in sorted(remove):
    print(f"  {rel}")
print(f"keeping {len(changed)} file(s) you changed since the install")
for rel in sorted(changed):
    if rel in aside:
        print(f"  kept (edited): {rel} -- {'saved' if apply_flag else 'would be saved'} as {SAVED}/{rel}")
    else:
        print(f"  kept (edited): {rel}")
if strays:
    print(f"keeping {len(strays)} file(s) in {ENGINE_DIR} that the install did not put there (yours, or records written while it ran)")
    for rel in strays[:20]:
        print(f"  kept (not installed): {rel}")
    if len(strays) > 20:
        print(f"  ... and {len(strays) - 20} more")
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
for rel, _, taken, _ in settings:
    if taken:
        print(f"{'taking' if apply_flag else 'would take'} {len(taken)} engine hook entr{'y' if len(taken) == 1 else 'ies'} out of {rel} (your other settings stay)")
        for t in taken:
            print(f"  {one_line(*t)}")
    others = own_hooks(rel) - len(taken)
    if others > 0:
        print(f"not touched: {others} hook(s) of your own in {rel}")
print("not touched: anything else in .mcp.json, .autonomous-team/ (state, config, backups)")
if os.path.isdir(os.path.join(root, "epics")):
    print("not touched: epics/ (your backlog)")
print(f"not touched: the engine's state folder outside the project: {state_folder() or 'none named in .autonomous-team/project.json'}")
saved = os.path.join(root, ".autonomous-team/adopted-originals")
# One folder per run; the .gitignore beside them is not a run.
backups = sorted(d for d in (os.listdir(saved) if os.path.isdir(saved) else [])
                 if re.fullmatch(r"[0-9A-Za-z._-]+", d) and os.path.isdir(os.path.join(saved, d)))
if backups:
    print("files the install replaced were saved before it did; to put a run's originals back:")
    for d in backups:
        print(f"  cp -a .autonomous-team/adopted-originals/{d}/. .")

if blockers:
    for why in blockers:
        print(f"  blocked: {why}", file=sys.stderr)
    cannot("uninstall_blocked", "uninstall cannot finish safely as the project is now (see blocked above)")
# The browser server is the one thing the engine may have put in .mcp.json; it
# comes out only while it is exactly as the engine wrote it. After the blocked
# check: a run that cannot finish changes nothing.
helper = os.path.join(engine, "scripts/lib/browser_check.py")
if os.path.isfile(helper):
    import subprocess
    sys.stdout.flush()
    subprocess.run([sys.executable, "-I", helper, "remove", root] + ([] if apply_flag else ["--dry-run"]))
    sys.stdout.flush()
if not apply_flag:
    print("preview only -- nothing was written. Run again with --apply to remove the files listed above.")
    sys.exit(10)

# --- apply ------------------------------------------------------------------

by_path = {e["path"]: e for e in entries}
removed = []
def copy_settings(rel):
    """A copy of the settings file as it is, before it is rewritten."""
    data = read_nofollow(os.path.join(root, rel))
    if data is None:
        cannot("settings_copy_failed", f"{rel} could not be copied")
    try:
        dfd = saved_dir(rel)
        try:
            fd = os.open(rel.rsplit("/", 1)[-1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
        finally:
            os.close(dfd)
    except OSError as exc:
        cannot("settings_copy_failed", f"{rel} could not be copied ({exc.strerror})")
    print(f"  {rel}: copy saved as {SAVED}/{rel}")


def stopped(exc_type, exc, tb):
    print(f"stopped: {exc}. Fix that and run this again; it finishes what is left.", file=sys.stderr)
    os._exit(20)


# The hooks go first: a run stopped halfway must not leave a hook whose file is gone.
rewrite = [rel for rel, text2, _, _ in settings if text2 is not None]
if rewrite or aside:
    ignore_saved()
for rel in rewrite:
    copy_settings(rel)
for rel in rewrite:
    text2, taken, why = strip_settings(rel)
    if text2 is None:
        cannot("uninstall_blocked", why or f"{rel} changed while this was running")
    try:
        root_files._write(os.path.join(root, rel), text2, root)
    except root_files.Refused as exc:
        cannot("uninstall_blocked", str(exc))
    for t in taken:
        print(f"  {rel}: removed {one_line(*t)}")
sys.excepthook = stopped

# This script and what it needs go after everything else but the manifest, so a
# stopped run can be started again from the project.
SELF = ("scripts/uninstall-engine.sh", "scripts/lib/project-root.sh", "scripts/lib/fx-paths.sh")


def remove_files(rels):
    for rel in rels:
        # Checked again on the file as it is right now, through directories opened without following links.
        if not delete_verified(rel, by_path[rel]["sha256"]):
            print(f"  kept (changed while running): {rel}")
            continue
        removed.append(rel)
        tidy(rel)


# Right before the first file goes, both settings files are read again: a hook or a
# command may have been written since the first look, also into a file that had none.
for rel in SETTINGS:
    _, taken, why = strip_settings(rel)
    if why or taken:
        print(f"cannot proceed (reason=uninstall_blocked): {why or f'{rel} changed while this was running'}. "
              "The engine's hooks are already out of your settings and no file has been removed; "
              "run this again to finish the job.", file=sys.stderr)
        sys.exit(20)

def remove_timer():
    """This project's snapshot timer goes too: it would keep calling a folder that is gone."""
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    folder = os.path.join(base, "systemd", "user")
    try:
        units = sorted(n for n in os.listdir(folder)
                       if n.startswith("loop-snapshot-refresh") and n.endswith(".service"))
    except OSError:
        return
    scripts = [os.path.join(root, sub, "scripts/refresh-loop-snapshot.sh") for sub in ("", ENGINE_DIR)]
    found = False
    for unit in units:
        try:
            with open(os.path.join(folder, unit), encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        # A unit records its project; an older one is told by the script it runs.
        record = re.search(r"^# fx-project=(.+)$", text, re.M)
        if record:
            if os.path.realpath(record.group(1)) != root:
                continue
        elif not any(re.search(rf"(?<![^\s\"'=]){re.escape(s)}(?![^\s\"'])", text) for s in scripts):
            continue
        found = True
        timer = unit[:-len(".service")] + ".timer"
        stopped_it = systemctl("disable", "--now", timer)
        for name in (timer, unit):
            try:
                os.unlink(os.path.join(folder, name))
            except FileNotFoundError:
                pass
        print(f"  {timer}: removed, it was this project's snapshot timer" if stopped_it else
              f"  {timer}: its unit files are removed, but systemctl could not stop it: "
              f"run systemctl --user stop {timer}")
    if found:
        systemctl("daemon-reload")


def systemctl(*args):
    try:
        subprocess.run(["systemctl", "--user", *args], check=True, capture_output=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return False
    return True


remove_timer()
saved = [rel for rel in sorted(aside) if save_aside(rel)]
remove_files(sorted(r for r in remove if not r.endswith(SELF)))
for rel in saved + [r for r in gone if in_scope(r)]:
    tidy(rel)

for pl in plans:
    if pl[0] != "do":
        continue
    _, rel, start, end, accept = pl
    try:
        res = root_files.block_remove(os.path.join(root, rel), start, end, accept, root=root, apply=True)
        print(f"  {rel}: engine section {res}")
    except root_files.Refused as exc:
        print(f"  kept (merged file): {rel}: {exc}")
remove_files(sorted(r for r in remove if r.endswith(SELF)))

for rel in ("CLAUDE.md", ".gitignore") + SETTINGS:
    if rel == LOCAL and rel not in rewrite:
        continue
    data = read_nofollow(os.path.join(root, rel)) if real_parents(rel) else None
    if data is None or not empty_of_yours(rel, data.decode("utf-8", "replace")):
        continue
    # Moved, not deleted: text written into it at this very moment is not lost.
    ignore_saved()
    if save_aside(rel, "emptied/"):
        print(f"  {rel}: removed, nothing of yours is in it (moved to {SAVED}/emptied/{rel})")
        tidy(rel)
gone_set =set(removed) | set(saved) | set(gone)
keep = [e for e in entries if e["path"] not in gone_set]
if keep:
    out = {"schema": 1, "engine_commit": doc.get("engine_commit"), "files": [e["raw"] for e in sorted(keep, key=lambda e: e["path"])]}
    if CREATED:
        # A later run still knows which root files the install made.
        out["created"] = [{"path": p, "sha256": CREATED[p]} for p in sorted(CREATED)]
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
