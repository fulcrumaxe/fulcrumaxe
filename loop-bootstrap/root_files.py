#!/usr/bin/env python3
"""Root-file rules for bootstrap.sh (safe-installer A3).

A repo's root files belong to its owner. The engine writes into them only
inside a marked section, or by adding keys, and never rewrites what is
outside. Everything here fails closed: a file it cannot read with certainty
is reported and left byte for byte as it was.

Subcommands (all exit 0 on success, 4 on a refusal; a refusal prints one
line on stderr and writes nothing):

  block-check FILE START END
      FILE (may be absent) carries zero marker pairs or exactly one pair,
      START before END, each alone on its line.
  block-apply FILE START END BLOCKFILE
      Put BLOCKFILE's text (which includes its own marker lines) in FILE:
      replace the existing pair and everything between it, or append when
      FILE has none, or create FILE. Text outside is untouched. Prints
      created | appended | replaced | unchanged.
  mcp-check FILE
      FILE (may be absent) is a JSON object, and its "mcpServers", if any,
      is an object. Full-line // comments (an older engine's template) are
      tolerated; nothing else that is not strict JSON is.
  mcp-merge FILE TEMPLATE
      Add the servers TEMPLATE names that FILE lacks. A server FILE already
      has is never changed. A template with no servers writes nothing, except
      that a FILE with full-line // comments is rewritten as plain JSON (its
      servers kept; the original saved under $FX_BACKUP_DIR, else FILE.bak).
      Prints created | merged | unchanged | none.
  json-check FILE
      FILE (may be absent) is a JSON object.
  copy SRC DST
      Write SRC's text to DST through the same safe write (never follows a
      symlink at DST or above it).
  path-check ROOT PATH...
  backup-check ROOT BACKUP_REL PATH...
      Refuse when any PATH (relative to ROOT), or a directory between ROOT and
      it, is a symlink. ROOT itself may be one.

Also importable, for scripts/uninstall-engine.sh: block_remove takes the
managed section out again, leaving everything else byte for byte. Importers pass the repo root explicitly; the
FX_TARGET_ROOT variable is only the installer's own way of saying the same.

Every write goes through _write: a unique temp file made with O_EXCL in the
file's own directory, fsynced, then renamed over the target with the target's
original mode. A symlink at the target, or in a directory between the repo
root (FX_TARGET_ROOT, default the file's own directory) and the target, is
refused, never replaced and never written through.

Also importable: dump_json_like(original_text, obj) serialises obj the way
original_text was written (indent width or tabs, trailing newline, non-ASCII
characters), so a merge into .claude/settings.json does not reformat it.
"""
import errno
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile

REFUSED = 4


class Refused(Exception):
    pass


# --- marked sections -------------------------------------------------------

def _root_for(path):
    return os.environ.get("FX_TARGET_ROOT") or os.path.dirname(os.path.abspath(path))


def _refuse_symlinks(path, root=None):
    """Refuse a symlink at path or in any directory between root and path."""
    apath = os.path.abspath(path)
    aroot = os.path.abspath(root or _root_for(path))
    cur = apath
    while True:
        if os.path.islink(cur):
            raise Refused(
                f"{cur}: is a symbolic link; refusing to read or write through it. "
                "Replace it with a regular file or directory and re-run."
            )
        parent = os.path.dirname(cur)
        # Stop below the root: the root itself may legitimately be a link.
        if parent == cur or parent == aroot or not (parent + os.sep).startswith(aroot + os.sep):
            break
        cur = parent


def _read(path, engine_file=False, root=None):
    if not engine_file:
        _refuse_symlinks(path, root)
    try:
        if not engine_file and os.path.exists(path) and not os.path.isfile(path):
            raise Refused(f"{path}: not a regular file, left untouched")
        # O_NOFOLLOW: a link swapped in after the check above is refused, not read.
        flags = os.O_RDONLY | (0 if engine_file else os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(os.open(path, flags), "r", encoding="utf-8", newline="") as f:
            return f.read()
    except FileNotFoundError:
        return None
    except OSError as exc:
        if not engine_file and getattr(exc, "errno", None) == errno.ELOOP:
            raise Refused(f"{path}: is a symbolic link; refusing to read through it.")
        raise
    except UnicodeDecodeError:
        raise Refused(f"{path}: not valid UTF-8 text, left untouched")


def _marker_lines(lines, marker):
    # A marker counts only when it is the whole line, starting in column 0
    # (CRLF tolerated; the same test as bootstrap's `grep -qxF`), and not inside
    # a fenced code block. Prose that mentions it does not count.
    found = []
    fence = None
    for i, ln in enumerate(lines):
        body = ln.rstrip("\r\n")
        m = re.match(r"^ {0,3}(`{3,}|~{3,})", body)
        if m:
            tick = m.group(1)[0]
            if fence is None:
                fence = tick
            elif fence == tick:
                fence = None
            continue
        if fence is None and body == marker:
            found.append(i)
    return found


def _locate(path, text, start, end):
    """Return (start_index, end_index) of the managed section, or None."""
    lines = text.splitlines(keepends=True)
    s = _marker_lines(lines, start)
    e = _marker_lines(lines, end)
    if not s and not e:
        return lines, None
    if len(s) != 1 or len(e) != 1:
        raise Refused(
            f"{path}: expected exactly one '{start}' and one '{end}' line, "
            f"found {len(s)} and {len(e)}; left untouched. Fix the markers "
            "by hand (keep one pair, or remove them all) and re-run."
        )
    if s[0] > e[0]:
        raise Refused(f"{path}: the end marker comes before the start marker; left untouched.")
    return lines, (s[0], e[0])


def block_check(path, start, end):
    text = _read(path)
    if text is not None:
        _locate(path, text, start, end)


def block_apply(path, start, end, blockfile):
    block = _read(blockfile, engine_file=True)
    if block is None or not block.strip():
        raise Refused(f"{blockfile}: block source is missing or empty; refusing to remove the section")
    block = block.rstrip("\n") + "\n"
    # The block must carry exactly one marker pair itself, or it could not be
    # found again (the next run would append a second copy).
    _locate(blockfile, block, start, end)
    if not _marker_lines(block.splitlines(keepends=True), start) \
            or not _marker_lines(block.splitlines(keepends=True), end):
        raise Refused(f"{blockfile}: block source lacks its own marker lines")
    text = _read(path)
    if text is None:
        _write(path, block)
        return "created"
    lines, span = _locate(path, text, start, end)
    if span is None:
        sep = ""
        if text and not text.endswith("\n"):
            sep += "\n"
        if text.strip():
            sep += "\n"
        new = text + sep + block
        _write(path, new)
        return "appended"
    s, e = span
    new = "".join(lines[:s]) + block + "".join(lines[e + 1:])
    if new == text:
        return "unchanged"
    _write(path, new)
    return "replaced"


def _write(path, text, root=None):
    _refuse_symlinks(path, root)
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    if os.path.lexists(path) and not os.path.isfile(path):
        raise Refused(f"{path}: not a regular file, left untouched")
    if os.path.exists(path):
        mode = stat.S_IMODE(os.stat(path).st_mode)
    else:
        umask = os.umask(0)
        os.umask(umask)
        mode = 0o666 & ~umask
    # mkstemp creates with O_CREAT|O_EXCL and a random name: a planted file or
    # symlink at a guessable temp name is never opened.
    fd, tmp = tempfile.mkstemp(prefix=".fx-", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def block_remove(path, start, end, accept=None, root=None, apply=True):
    """Take the managed section (marker lines included) out of PATH.

    Returns "absent" (no markers, or no file), "edited" (the section is not what
    accept(section_text) vouches for; left in place) or "removed". Text outside
    the markers is kept byte for byte, apart from the one blank line the append
    put in front of the section. A missing, duplicate or misordered marker
    raises Refused. With apply=False nothing is written.
    """
    text = _read(path, root=root)
    if text is None:
        return "absent"
    lines, span = _locate(path, text, start, end)
    if span is None:
        return "absent"
    s, e = span
    if accept is not None and not accept("".join(lines[s:e + 1])):
        return "edited"
    before = lines[:s]
    if before and not before[-1].strip():
        before = before[:-1]
    if apply:
        _write(path, "".join(before) + "".join(lines[e + 1:]), root)
    return "removed"


def copy_file(src, dst):
    text = _read(src, engine_file=True)
    if text is None:
        raise Refused(f"{src}: missing")
    _write(dst, text)


def path_check(root, paths):
    for rel in paths:
        _refuse_symlinks(os.path.join(root, rel), root)


def backup_check(root, backup_rel, paths):
    """Refuse, before anything is written, a backup folder the installer cannot
    safely fill: a link or non-directory anywhere on BACKUP_REL or on the
    directories above each saved PATH, or a destination that already exists."""
    cur = os.path.abspath(root)
    parts = [p for p in backup_rel.split("/") if p]
    chain = []
    for part in parts:
        cur = os.path.join(cur, part)
        chain.append(cur)
    for rel in paths:
        chain.extend(os.path.join(os.path.abspath(root), backup_rel, *sub)
                     for sub in _prefixes(os.path.dirname(rel)))
        dest = os.path.join(os.path.abspath(root), backup_rel, rel)
        if os.path.lexists(dest):
            raise Refused(f"{dest}: already exists; refusing to overwrite a saved original.")
    for c in chain:
        if os.path.islink(c):
            raise Refused(f"{c}: is a symbolic link; refusing to save originals through it. "
                          "Replace it with a real directory and re-run.")
        if os.path.lexists(c) and not os.path.isdir(c):
            raise Refused(f"{c}: not a directory; refusing to save originals there.")


def _prefixes(reldir):
    parts = [p for p in reldir.split("/") if p and p != "."]
    return [parts[:i] for i in range(1, len(parts) + 1)]


# --- JSON that keeps the file's look ---------------------------------------

def dump_json_like(original_text, obj):
    indent = 2
    m = re.search(r"^([ \t]+)\S", original_text or "", re.M)
    if m:
        ws = m.group(1)
        indent = "\t" if ws.startswith("\t") else len(ws)
    ascii_only = bool(re.search(r"\\u[0-9a-fA-F]{4}", original_text or ""))
    out = json.dumps(obj, indent=indent, ensure_ascii=ascii_only)
    if original_text is None or original_text.endswith("\n"):
        out += "\n"
    return out


def write_json_like(path, original_text, obj, root=None):
    _write(path, dump_json_like(original_text, obj), root)


# --- .mcp.json -------------------------------------------------------------

def _strip_full_line_comments(text):
    """Drop only lines whose first non-space characters are //. Nothing inline."""
    return "".join(l for l in text.splitlines(True) if not l.lstrip(" \t").startswith("//"))


def _load_mcp(path, text):
    """Parse .mcp.json. Returns (data, had_comments).

    Engines before 0.1 wrote a template with full-line // comments. When strict
    JSON fails, one conservative retry is made with those lines removed (no
    inline comments, no trailing commas); anything still unparseable is refused
    with the strict parser's message.
    """
    had_comments = False
    try:
        try:
            data = json.loads(text)
        except ValueError as exc:
            stripped = _strip_full_line_comments(text)
            if stripped == text:
                raise
            try:
                data = json.loads(stripped)
            except ValueError:
                raise exc
            had_comments = True
    except RecursionError:
        raise Refused(f"{path}: JSON nested too deeply; left untouched.")
    except ValueError as exc:
        raise Refused(f"{path}: not valid JSON ({exc}); left untouched. Fix it and re-run.")
    if not isinstance(data, dict):
        raise Refused(f"{path}: top level is not a JSON object; left untouched.")
    if "mcpServers" in data and not isinstance(data["mcpServers"], dict):
        raise Refused(f"{path}: \"mcpServers\" is not an object; left untouched.")
    return data, had_comments


def _make_checked_dir(bdir, root):
    """Create bdir one component at a time below root, refusing any link or non-dir."""
    abdir = os.path.abspath(bdir)
    aroot = os.path.abspath(root)
    if not (abdir + os.sep).startswith(aroot + os.sep):
        # Outside the root: only the leaf is ours to check.
        aroot = os.path.dirname(abdir)
    rel = os.path.relpath(abdir, aroot)
    cur = aroot
    for part in ([] if rel == "." else rel.split(os.sep)):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise Refused(f"{cur}: is a symbolic link; refusing to save the original through it.")
        if os.path.lexists(cur):
            if not os.path.isdir(cur):
                raise Refused(f"{cur}: not a directory; refusing to save the original there.")
        else:
            try:
                os.mkdir(cur)
            except FileExistsError:
                raise Refused(f"{cur}: appeared while saving the original; refusing.")
    return abdir


def _save_original(path, text):
    """Keep the replaced bytes: under FX_BACKUP_DIR (the installer's per-run
    adopted-originals directory) when set, else a .bak sibling. Returns the place.
    Never follows a link and never overwrites: any problem refuses (exit 4)."""
    root = _root_for(path)
    bdir = os.environ.get("FX_BACKUP_DIR")
    if bdir:
        _refuse_symlinks(bdir, root)
        _make_checked_dir(bdir, root)
        dest = os.path.join(bdir, os.path.basename(path))
    else:
        dest = path + ".bak"
    _refuse_symlinks(dest, root)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(dest, flags, 0o600)
    except FileExistsError:
        raise Refused(f"{dest}: already exists; refusing to overwrite a saved original. "
                      "Move it aside and re-run.")
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise Refused(f"{dest}: is a symbolic link; refusing to write through it.")
        raise
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        try:
            os.unlink(dest)
        except OSError:
            pass
        raise
    return dest


def mcp_check(path):
    text = _read(path)
    if text is not None:
        _load_mcp(path, text)


def json_check(path):
    """FILE (may be absent) is a JSON object, nested no deeper than the parser allows."""
    text = _read(path)
    if text is None:
        return
    try:
        data = json.loads(text)
    except RecursionError:
        raise Refused(f"{path}: JSON nested too deeply; left untouched.")
    except ValueError as exc:
        raise Refused(f"{path}: not valid JSON ({exc}); left untouched. Fix it and re-run.")
    if not isinstance(data, dict):
        raise Refused(f"{path}: top level is not a JSON object; left untouched.")


def mcp_merge(path, template):
    ttext = _read(template, engine_file=True)
    if ttext is None:
        return "none"
    try:
        tdata = json.loads(ttext)
    except RecursionError:
        raise Refused(f"{template}: engine template nested too deeply")
    except ValueError as exc:
        raise Refused(f"{template}: engine template is not valid JSON ({exc})")
    servers = tdata.get("mcpServers") if isinstance(tdata, dict) else None
    if not isinstance(servers, dict):
        servers = {}
    text = _read(path)
    if text is None:
        if not servers:
            return "none"
        _write(path, dump_json_like(None, {"mcpServers": servers}))
        return "created"
    data, had_comments = _load_mcp(path, text)
    have = data.setdefault("mcpServers", {})
    added = [k for k in servers if k not in have]
    if not added and not had_comments:
        return "unchanged" if servers else "none"
    for k in added:
        have[k] = servers[k]
    saved = _save_original(path, text)
    if had_comments:
        print(f"{path}: comments removed (the file had // comment lines from an older engine template); "
              f"original saved to {saved}", file=sys.stderr)
        write_json_like(path, _strip_full_line_comments(text), data)
    else:
        print(f"{path}: the engine added a server to it; original saved to {saved}", file=sys.stderr)
        write_json_like(path, text, data)
    return "merged"


# Written by the installer but merged or configured, so the manifest does not list them.
ALSO_INSTALLED = (
    ".gitignore", "CLAUDE.md", ".mcp.json", "requirements.txt", "requirements-fulcrumaxe.txt",
    ".claude/settings.json", ".autonomous-team/config.json", ".autonomous-team/project.json",
    ".autonomous-team/engine-install.json", ".autonomous-team/engine-files.json",
    ".autonomous-team/jsonl-rotation.json",
)
# Edited after the install (the interview, the code copy, a later run), so no
# content is recorded for them.
EDITED_LATER = {".gitignore"} | {p for p in ALSO_INSTALLED if p.startswith(".autonomous-team/")}


def installed_files(target, manifest):
    """The files of this install that are on disk, as sorted relative paths."""
    with open(os.path.join(target, manifest), encoding="utf-8") as f:
        listed = [row["path"] for row in json.load(f)["files"]]
    present = {p for p in {*listed, *ALSO_INSTALLED} if os.path.isfile(os.path.join(target, p))}
    # .gitignore itself may only come into being with this block.
    return sorted(present | {".gitignore"})


def _git(args, **kw):
    try:
        return subprocess.run(["git", *args], capture_output=True, text=True, **kw)
    except OSError as exc:
        raise Refused(f"git could not be run: {exc}")


def _ignored(real, rules, paths, overlay=None):
    """{path: (source, line, rule)} for the paths git ignores, asked of git itself.

    The rules are those of the project at `real` (nested .gitignore files,
    .git/info/exclude, the global ignore file) with `rules` as its root
    .gitignore. They are put together in an empty repository, so that neither
    the project nor an unfinished install of it is touched.
    """
    found = _git(["-C", real, "rev-parse", "--git-path", "info/exclude"])
    if found.returncode != 0:
        raise Refused(f"git cannot read the ignore rules of {real}: {found.stderr.strip()}")
    exclude = os.path.join(real, found.stdout.rstrip("\n"))
    own = _git(["-C", real, "config", "--path", "core.excludesFile"])
    options = ["-c", "core.excludesFile=" + os.path.join(real, own.stdout.rstrip("\n"))] \
        if own.returncode == 0 else []
    with tempfile.TemporaryDirectory() as tmp:
        init = _git(["init", "-q", tmp])
        if init.returncode != 0:
            raise Refused(f"git init failed: {init.stderr.strip()}")
        try:
            os.makedirs(os.path.join(tmp, ".git", "info"), exist_ok=True)
            if os.path.isfile(exclude):
                shutil.copyfile(exclude, os.path.join(tmp, ".git", "info", "exclude"))
            folders = set()
            for path in paths:
                parts = path.rstrip("/").split("/")
                above = len(parts) if path.endswith("/") else len(parts) - 1
                folders.update("/".join(parts[:i]) for i in range(1, above + 1))
            for folder in sorted(folders):
                os.makedirs(os.path.join(tmp, folder), exist_ok=True)
                for base in filter(None, (real, overlay)):
                    nested = os.path.join(base, folder, ".gitignore")
                    if os.path.isfile(nested) and not os.path.islink(nested):
                        shutil.copyfile(nested, os.path.join(tmp, folder, ".gitignore"))
            with open(os.path.join(tmp, ".gitignore"), "w", encoding="utf-8", newline="") as f:
                f.write(rules)
        except OSError as exc:
            raise Refused(f"cannot put the ignore rules of {real} together: {exc}")
        res = _git([*options, "--git-dir", os.path.join(tmp, ".git"), "--work-tree", tmp,
                    "check-ignore", "--no-index", "-v", "-z", "--stdin"],
                   cwd=tmp, input="".join(p + "\0" for p in paths))
    if res.returncode not in (0, 1):
        raise Refused(f"git check-ignore failed: {res.stderr.strip()}")
    fields = res.stdout.split("\0")
    return {path: (source, number, rule)
            for source, number, rule, path in zip(*[iter(fields)] * 4) if not rule.startswith("!")}


def _sha(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return None


def created_map(value):
    """"created" of the manifest as {path: sha256 or None}.

    It is written as [{"path":, "sha256":}]. Older installs wrote {path: sha256},
    which secret scanners take for keys where a name says "token" or "auth".
    """
    if isinstance(value, dict):
        return dict(value)
    if isinstance(value, list):
        return {r["path"]: r.get("sha256") for r in value if isinstance(r, dict) and isinstance(r.get("path"), str)}
    return {}


def record_created(target, manifest, real):
    """Write "created" into the manifest: what the installer itself brought.

    Each path with the sha256 of what it wrote, or null, for scripts/lib/add_installed.py.
    A file that was in the project before (`real`, as it was before this run) is
    never in it. Earlier runs' entries are kept. A file the person has changed
    since keeps its old sum, so that their change is not force-added.
    """
    path = os.path.join(target, manifest)
    data = json.loads(_read(path, root=target))
    old_text = _read(os.path.join(real, manifest))
    try:
        before = created_map(json.loads(old_text).get("created")) if old_text else {}
    except (ValueError, TypeError, AttributeError, RecursionError):
        before = {}
    wrote = {row["path"]: row.get("sha256") for row in data["files"]}
    created = {}
    for name in installed_files(target, manifest):
        now = os.path.join(target, name)
        then = os.path.join(real, name)
        existed = os.path.lexists(then)
        if not os.path.isfile(now) or (existed and name not in before):
            continue
        if name in EDITED_LATER:
            created[name] = None
            continue
        new, old = _sha(now), before.get(name)
        untouched = not existed or old is None or _sha(then) == old
        created[name] = new if untouched or wrote.get(name) == new else old
    data["created"] = [{"path": name, "sha256": digest} for name, digest in created.items()]
    _write(path, json.dumps(data, indent=1) + "\n", target)


def hidden_files(target, manifest, real):
    """"file (rule)" for every installed file git would still leave out.

    A file that was the person's before (neither created by the installer nor
    listed by an earlier run) is prefixed "yours: ": it stays out on purpose.
    """
    tracked = _git(["-C", real, "ls-files", "-z"])
    paths = [p for p in installed_files(target, manifest) if p not in set(tracked.stdout.split("\0"))]
    rules = _read(os.path.join(target, ".gitignore")) or ""
    created = created_map(json.loads(_read(os.path.join(target, manifest), root=target)).get("created"))
    earlier = set()
    old_text = _read(os.path.join(real, manifest))
    if old_text:
        try:
            earlier = {row["path"] for row in json.loads(old_text)["files"]}
        except (ValueError, KeyError, TypeError, RecursionError):
            pass
    lines = []
    for path, (source, number, rule) in _ignored(real, rules, paths, overlay=target).items():
        yours = path not in created and path not in earlier and os.path.lexists(os.path.join(real, path))
        lines.append(f"{'yours: ' if yours else ''}{path} (rule {rule!r} in {source} line {number})")
    return lines


def main(argv):
    cmd, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    try:
        if cmd == "block-check" and len(args) == 3:
            block_check(*args)
        elif cmd == "block-apply" and len(args) == 4:
            print(block_apply(*args))
        elif cmd == "record-created" and len(args) == 3:
            record_created(*args)
        elif cmd == "hidden-files" and len(args) == 3:
            for line in hidden_files(*args):
                print(line)
        elif cmd == "mcp-check" and len(args) == 1:
            mcp_check(*args)
        elif cmd == "mcp-merge" and len(args) == 2:
            print(mcp_merge(*args))
        elif cmd == "json-check" and len(args) == 1:
            json_check(*args)
        elif cmd == "copy" and len(args) == 2:
            copy_file(*args)
        elif cmd == "backup-check" and len(args) >= 2:
            backup_check(args[0], args[1], args[2:])
        elif cmd == "path-check" and len(args) >= 2:
            path_check(args[0], args[1:])
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except Refused as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return REFUSED
    except RecursionError:
        print("ERROR: input nested too deeply; left untouched.", file=sys.stderr)
        return REFUSED
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
