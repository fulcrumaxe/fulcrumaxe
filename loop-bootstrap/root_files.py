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


KEEP_START = "# >>> engine files that stay stageable (generated) >>>"
KEEP_END = "# <<< engine files that stay stageable <<<"
# Written by the installer but merged or configured, so the manifest does not list them.
ALSO_INSTALLED = (
    ".gitignore", "CLAUDE.md", ".mcp.json", "requirements.txt", "requirements-fulcrumaxe.txt",
    ".claude/settings.json", ".autonomous-team/config.json", ".autonomous-team/project.json",
    ".autonomous-team/engine-install.json", ".autonomous-team/engine-files.json",
    ".autonomous-team/jsonl-rotation.json",
)


MANAGED_START = "# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>"
MANAGED_END = "# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<"
LEFT = "# left ignored: "


ENGINE_FOLDER = ".fulcrumaxe/engine/"
# A folder of the person's that would need more per-file lines than this.
MOST_LINES = 150


class TooHidden(Exception):
    """The person's ignore rule hides too much of the engine to open file by file."""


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


def _without_block(text):
    """The .gitignore as its owner wrote it: without the engine's marked block."""
    lines = text.split("\n")
    if MANAGED_START in lines and MANAGED_END in lines:
        a, b = lines.index(MANAGED_START), lines.index(MANAGED_END)
        if a < b:
            del lines[a:b + 1]
    return "\n".join(lines)


def _earlier(text):
    """(files an earlier run kept stageable, files it left ignored), from its block."""
    lines = text.split("\n")
    kept, left = set(), set()
    if KEEP_START in lines and KEEP_END in lines:
        for line in lines[lines.index(KEEP_START) + 1:lines.index(KEEP_END)]:
            if line.startswith("!/") and not line.endswith("/"):
                kept.add(re.sub(r"\\(.)", r"\1", line[2:]))
            elif line.startswith(LEFT):
                left.add(line[len(LEFT):])
    return kept, left


def keep_lines(target, manifest, real):
    """.gitignore negations, only where a rule of the person's hides our file.

    After these lines git sees nothing of the person's that it did not see
    before: a file that was there and ignored stays ignored. Where their rules
    ignore a whole folder, it is opened and its contents closed again before our
    files are named. The engine's own folder is opened as one. `real` is the
    project as it was before this run.
    """
    text = _read(os.path.join(real, ".gitignore")) or ""
    theirs = _without_block(text)
    kept, left_before = _earlier(text)
    paths = installed_files(target, manifest)
    ignored = _ignored(real, theirs, paths)
    negate, left, engine = [], [], False
    for path in paths:
        if path not in ignored:
            continue
        source = ignored[path][0]
        if source != ".gitignore" and source.endswith("/.gitignore"):
            continue  # a nested file outranks the root one: named afterwards
        if path.startswith(ENGINE_FOLDER):
            engine = True
        elif path not in kept and (path in left_before or os.path.lexists(os.path.join(real, path))):
            left.append(path)
        else:
            negate.append(path)
    folders = set()
    for path in negate + ([ENGINE_FOLDER + "x"] if engine else []):
        parts = path.split("/")
        folders.update("/".join(parts[:i]) + "/" for i in range(1, len(parts)))
    closed = _ignored(real, theirs, sorted(folders)) if folders else {}
    for folder in sorted(closed):
        count = sum(1 for p in negate if p.startswith(folder))
        if count > MOST_LINES:
            source, number, rule = closed[folder]
            raise TooHidden(
                f"your rule '{rule}' ({source} line {number}) hides {count} files the engine needs in git "
                f"under {folder}. Change it so that it names only your own files there, then run this again.")
    lines = []
    for name in sorted(set(closed) | set(negate)):
        escaped = re.sub(r"([\\*?\[\]])", r"\\\1", name)
        lines.append("!/" + escaped)
        # The engine's folder holds nothing of theirs, so it stays open.
        if name in closed and name != ENGINE_FOLDER:
            lines.append("/" + escaped + "*")
    if engine:
        lines.append("!/" + ENGINE_FOLDER + "**")
    return lines + [LEFT + p for p in left]


def ignore_block(template, target, manifest, out, real):
    """The .gitignore template with the negations for the installed files right
    after its first line, so that its own private rules come after them."""
    lines = _read(template, engine_file=True).splitlines()
    try:
        keep = keep_lines(target, manifest, real)
    except Refused as exc:
        # Without git's answer nothing is opened.
        print(f"WARNING: {exc}; no ignore rule of yours is overridden.", file=sys.stderr)
        keep = []
    lines[1:1] = [KEEP_START, *keep, KEEP_END, ""]
    with open(out, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def hidden_files(target, manifest, real):
    """"file (rule)" for every installed file git would still leave out."""
    paths = installed_files(target, manifest)
    rules = _read(os.path.join(target, ".gitignore")) or ""
    return [f"{path} (rule {rule!r} in {source} line {number})"
            for path, (source, number, rule) in _ignored(real, rules, paths, overlay=target).items()]


def main(argv):
    cmd, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    try:
        if cmd == "block-check" and len(args) == 3:
            block_check(*args)
        elif cmd == "block-apply" and len(args) == 4:
            print(block_apply(*args))
        elif cmd == "ignore-block" and len(args) == 5:
            ignore_block(*args)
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
    except (Refused, TooHidden) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return REFUSED
    except RecursionError:
        print("ERROR: input nested too deeply; left untouched.", file=sys.stderr)
        return REFUSED
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
