#!/usr/bin/env python3
"""Move a layout 1 install to layout 2 (NS-B5). Called by bootstrap.sh --migrate-layout.

  plan   TARGET ENGINE_ROOT SLUG PLAN.json
      Before bootstrap writes anything: finish or undo an interrupted earlier
      move, decide the install is layout 1 (fx_engine.fx_paths is the resolver),
      refuse while a run is live, build the reference payload, and sort every
      file the old install wrote into "move" (the engine's, unedited, tracked
      by git) or "keep" (anything else, with the reason).
        exit 0 go on; 11 already layout 2, nothing to do; 12 a run is live;
        13 unsafe tree (a symlink in the way, no install stamp, bad stamp).
  finish TARGET PLAN.json
      After bootstrap has installed the layout-2 copy beside the old one:
      rewrite the hook commands, drop the legacy CLAUDE.md block, move the old
      files into a trash directory, write shims, write the report, and only then
      stamp "layout": 2. The stamp is the commit point. Any failure puts the
      moved files back (an interrupted run is put back by the next plan); the
      layout-2 copy installed beside them stays until a run finishes.

Nothing here follows a symlink: every path is walked from the repo root with
O_NOFOLLOW directory descriptors, and a link met in the way is never touched.
Undo, after a finished migration, is git: the report prints the commands, and
only files git can restore are ever moved.
"""
import hashlib
import importlib.util
import json
import os
import re
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import root_files  # noqa: E402

EXIT_NOOP, EXIT_LIVE, EXIT_UNSAFE = 11, 12, 13
ENGINE_REL = ".fulcrumaxe/engine"
TRASH = ".autonomous-team/migration-trash"
INSTALL_JSON = ".autonomous-team/engine-install.json"
MANIFEST = ".autonomous-team/engine-files.json"
REPORT = ENGINE_REL + "/migration-report.md"
SHIMS_JSON = ENGINE_REL + "/legacy-shims.json"
LEGACY_START = "<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->"
LEGACY_END = "<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->"
SHIM_NAMES = ("start-the-day.sh", "merge-and-hook.sh", "coldstart.sh",
              "update-check.sh", "update-apply.sh", "bootstrap-github-labels.sh")
# Never moved: merged or user-owned files, state, and per-user memory.
NOT_ENGINE = {"CLAUDE.md", ".gitignore", ".mcp.json", "requirements.txt",
              "requirements-fulcrumaxe.txt", ".claude/settings.json"}
NOT_ENGINE_PREFIXES = (".autonomous-team/", ".claude/projects/", ".fulcrumaxe/", ".git/")
SHIM_TEXT = """#!/usr/bin/env bash
# Forwarder left by the layout 2 migration (see {shims}); removed by the first update after the window.
echo "deprecated: scripts/{n} moved to {eng}/scripts/{n}" >&2
exec bash "$(cd "$(dirname "${{BASH_SOURCE[0]}}")/.." && pwd)/{eng}/scripts/{n}" "$@"
"""


SHIM_MARK = b"#!" + b"/usr/bin/env bash\n# Forwarder left by the layout 2 migration"


class Unsafe(Exception):
    pass


def say(msg):
    print("migrate-layout: " + msg)


def sha_bytes(b):
    return hashlib.sha256(b).hexdigest()


# --- no-follow file access ---------------------------------------------------
def _parts(rel):
    """Split a repo-relative path; refuse anything that could leave the repo."""
    if not isinstance(rel, str) or not rel or rel.startswith("/") or "\0" in rel or "\\" in rel:
        raise Unsafe("not a path inside the repo: %r" % (rel,))
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise Unsafe("not a path inside the repo: %r" % (rel,))
    return parts


def _dirfd(root, parts, make=False):
    """A descriptor for root/parts, never through a link. None when absent."""
    for p in parts:
        if p in ("", ".", "..") or "/" in p or "\0" in p:
            raise Unsafe("not a path inside the repo: %r" % (p,))
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    for p in parts:
        try:
            nfd = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        except FileNotFoundError:
            if not make:
                os.close(fd)
                return None
            os.mkdir(p, 0o755, dir_fd=fd)
            nfd = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        except OSError as e:
            os.close(fd)
            if e.errno in (40, 20):  # ELOOP / ENOTDIR: a link or a file in the way
                raise Unsafe(os.path.join(*parts) + " has a symlink or a file where a directory should be")
            raise
        os.close(fd)
        fd = nfd
    return fd


def kind(root, rel):
    """absent | file | link | other, without following anything."""
    parts = _parts(rel)
    pfd = _dirfd(root, parts[:-1])
    if pfd is None:
        return "absent"
    try:
        st = os.stat(parts[-1], dir_fd=pfd, follow_symlinks=False)
    except FileNotFoundError:
        return "absent"
    finally:
        os.close(pfd)
    return "link" if stat.S_ISLNK(st.st_mode) else "file" if stat.S_ISREG(st.st_mode) else "other"


def read(root, rel):
    parts = _parts(rel)
    pfd = _dirfd(root, parts[:-1])
    if pfd is None:
        return None
    try:
        fd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW, dir_fd=pfd)
    except (FileNotFoundError, OSError):
        return None
    finally:
        os.close(pfd)
    with os.fdopen(fd, "rb") as f:
        return f.read()


def create(root, rel, data, mode=0o644):
    """Write a NEW file (O_EXCL); never replaces or follows anything."""
    parts = _parts(rel)
    pfd = _dirfd(root, parts[:-1], make=True)
    try:
        fd = os.open(parts[-1], os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=pfd)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(parts[-1], mode, dir_fd=pfd, follow_symlinks=False) if os.chmod in os.supports_dir_fd else None
    finally:
        os.close(pfd)


def rename(root, src, dst):
    sp, dp = _parts(src), _parts(dst)
    sfd = _dirfd(root, sp[:-1])
    dfd = _dirfd(root, dp[:-1], make=True)
    try:
        os.rename(sp[-1], dp[-1], src_dir_fd=sfd, dst_dir_fd=dfd)
    finally:
        os.close(sfd)
        os.close(dfd)


def unlink(root, rel):
    parts = _parts(rel)
    pfd = _dirfd(root, parts[:-1])
    if pfd is None:
        return
    try:
        os.unlink(parts[-1], dir_fd=pfd)
    except FileNotFoundError:
        pass
    finally:
        os.close(pfd)


def rmdir_if_empty(root, rel):
    parts = _parts(rel)
    pfd = _dirfd(root, parts[:-1])
    if pfd is None:
        return
    try:
        os.rmdir(parts[-1], dir_fd=pfd)
    except OSError:
        pass
    finally:
        os.close(pfd)


# --- layout 2 destinations (the same map bootstrap.sh's fx_dest uses) --------
def l2_dest(rel):
    top = rel.split("/")[0]
    if top == "backend":                       # the engine package before its rename
        return ENGINE_REL + "/fx_engine" + rel[len("backend"):]
    if top in ("fx_engine", "scripts", "hooks", "templates"):
        return ENGINE_REL + "/" + rel
    if rel.startswith((".claude/agents/", ".claude/commands/")) and rel.endswith(".md") and rel.count("/") == 2:
        d, n = rel.rsplit("/", 1)
        return d + "/fx-" + n
    return None                                # stays where it is in layout 2


# --- recovery of an interrupted move -----------------------------------------
SLOT_RE = re.compile(r"\.autonomous-team/migration-trash/[0-9]{5}")


def journal_entry_ok(e):
    """The journal sits in the repo, so a repo can ship one. Act only on an entry
    shaped like the ones finish writes: a numbered slot in the trash directory and
    an engine payload path that stays inside the repo."""
    try:
        if not isinstance(e, dict) or not isinstance(e.get("slot"), str) or not SLOT_RE.fullmatch(e["slot"]):
            return False
        rel = e.get("rel")
        _parts(rel)
        return l2_dest(rel) is not None and rel not in NOT_ENGINE and not rel.startswith(NOT_ENGINE_PREFIXES)
    except Unsafe:
        return False


def recover(root, apply=True):
    """Put back what an interrupted run moved. With apply=False (a preview) only
    report that a journal is pending; nothing is read as an instruction."""
    j = read(root, TRASH + "/journal.jsonl")
    if j is None:
        return
    if not apply:
        say("an interrupted earlier migration is pending; a real run puts its files back first")
        return
    n = ignored = 0
    for line in j.decode(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            ignored += 1
            continue
        if not journal_entry_ok(e):
            ignored += 1
            continue
        try:
            if kind(root, e["slot"]) != "file":
                continue
            if is_shim(root, e["rel"]):
                unlink(root, e["rel"])
            if kind(root, e["rel"]) == "absent":
                rename(root, e["slot"], e["rel"])
                n += 1
        except Unsafe:
            ignored += 1
    _clear_trash(root)
    say("an interrupted earlier migration was undone (%d file(s) put back, %d journal line(s) ignored); starting again"
        % (n, ignored))


def is_shim(root, rel):
    return kind(root, rel) == "file" and (read(root, rel) or b"").startswith(SHIM_MARK)


def _clear_trash(root):
    pfd = _dirfd(root, TRASH.split("/"))
    if pfd is None:
        return
    try:
        for name in os.listdir(pfd):
            try:
                os.unlink(name, dir_fd=pfd)
            except IsADirectoryError:
                pass
    finally:
        os.close(pfd)
    rmdir_if_empty(root, TRASH)


# --- layout, live runs -------------------------------------------------------
def detect_layout(root, engine_root):
    """1 or 2, by fx_paths (the NS-B1/B4 resolver); None when there is no install."""
    spec = importlib.util.spec_from_file_location("fx_paths", os.path.join(engine_root, "fx_engine", "fx_paths.py"))
    mod = importlib.util.module_from_spec(spec)
    old = {k: os.environ.pop(k, None) for k in ("FX_LAYOUT", "FX_ENGINE_DIR")}
    os.environ["FX_PROJECT_ROOT"] = root
    # The resolver checks that a layout 2 install is read from its own engine dir.
    eng2 = os.path.join(root, ENGINE_REL)
    if os.path.isdir(eng2) and not os.path.islink(eng2):
        os.environ["FX_ENGINE_DIR"] = eng2
    try:
        spec.loader.exec_module(mod)
        lay = mod.layout()
    except Exception as e:
        raise Unsafe("cannot tell the layout of %s: %s" % (root, e))
    finally:
        os.environ.pop("FX_PROJECT_ROOT", None)    # never leak into the reference build
        os.environ.pop("FX_ENGINE_DIR", None)
        for k, v in old.items():
            if v is not None:
                os.environ[k] = v
    if kind(root, INSTALL_JSON) != "file":
        raise Unsafe("no %s: this is not an install the migration can recognise" % INSTALL_JSON)
    return lay


def _alive(pid):
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except (PermissionError, ValueError, TypeError, OverflowError):
        return isinstance(pid, int) or str(pid).isdigit()
    return True


def live_runs(root):
    """(found, notes). A run is live when an agent the engine registered still has
    a process: an active worktrees.json entry, or a fleet.db row for this project
    (matched by project name, and by path when the table has a path column). A row
    whose pid is unknown (0) counts as live. Runs on other hosts or in sandboxes
    are not visible to this check, and the notes say so."""
    found, notes = [], []
    raw = read(root, ".autonomous-team/worktrees.json")
    if raw:
        try:
            for e in json.loads(raw):
                if e.get("status") == "active" and any(_alive(e.get(k)) for k in ("pid", "parent_pid") if e.get(k)):
                    found.append("worktree %s (%s)" % (e.get("id"), e.get("role")))
        except (ValueError, AttributeError):
            raise Unsafe("cannot read .autonomous-team/worktrees.json to check for a live run")
        notes.append("worktree registry checked")
    else:
        notes.append("no worktree registry in this repo")
    names = {os.path.basename(root)}
    try:
        c = json.loads(read(root, ".autonomous-team/config.json") or b"{}")
        if c.get("project_name"):
            names.add(str(c["project_name"]))
        if "/" in str(c.get("repo") or ""):
            names.add(c["repo"].rsplit("/", 1)[-1])
    except (ValueError, AttributeError):
        pass
    db = os.path.join(os.environ.get("AUTONOMOUS_FLEET_STATE_DIR") or os.path.expanduser("~/.autonomous-fleet-state"), "fleet.db")
    if not os.path.exists(db):
        notes.append("no fleet database on this host (%s)" % db)
    else:
        try:
            con = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
            try:
                cols = [r[1] for r in con.execute("PRAGMA table_info(agents)")]
                pathcols = [c for c in cols if c in ("path", "cwd", "root", "repo_path", "project_path")]
                n = 0
                for row in con.execute("SELECT * FROM agents"):
                    d = dict(zip(cols, row))
                    mine = d.get("project_name") in names or any(d.get(c) == root for c in pathcols)
                    if mine:
                        n += 1
                        pid = d.get("pid")
                        if pid is None:
                            pid = 0
                        if type(pid) is not int:
                            raise Unsafe("the fleet database holds a pid that is not a number (%r) for agent %s; "
                                         "cannot tell whether a run is live" % (pid, d.get("agent_id")))
                        if pid <= 0 or _alive(pid):
                            found.append("fleet agent %s (%s)" % (d.get("agent_id"), d.get("role")))
                notes.append("fleet database checked (%d row(s) for this project)" % n)
            finally:
                con.close()
        except sqlite3.OperationalError as e:
            if "no such table" in str(e):
                notes.append("fleet database has no agents table")
            else:
                raise Unsafe("cannot read the fleet database to check for a live run: %s" % e)
    notes.append("runs on other hosts or in sandboxes are not visible to this check")
    return found, notes


# --- plan ---------------------------------------------------------------------
def _trusted_commit(engine_root, commit):
    """The recorded commit is data from the repo being migrated: use it only when
    it is a full hash that is an ancestor of the engine's own main branch."""
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
        return False
    for ref in ("origin/main", "main"):
        if subprocess.run(["git", "-C", engine_root, "rev-parse", "--verify", "-q", ref + "^{commit}"],
                          capture_output=True).returncode == 0:
            return subprocess.run(["git", "-C", engine_root, "merge-base", "--is-ancestor", commit, ref],
                                  capture_output=True).returncode == 0
    return False


def reference_build(root, engine_root, slug, tmp):
    """Run the bootstrap that wrote this install (its recorded commit, when the
    engine tree has it; this engine's own layout-1 payload otherwise) into an
    empty repo and return that tree's path."""
    ref_engine = engine_root
    try:
        commit = json.loads(read(root, INSTALL_JSON) or b"{}").get("engine_commit")
    except ValueError:
        commit = None
    if _trusted_commit(engine_root, commit):
        head = subprocess.run(["git", "-C", engine_root, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if commit != head:
            ref_engine = os.path.join(tmp, "ref-engine")
            os.mkdir(ref_engine)
            arc = subprocess.run(["git", "-C", engine_root, "archive", commit], capture_output=True)
            if arc.returncode == 0 and subprocess.run(["tar", "-x", "-C", ref_engine], input=arc.stdout).returncode == 0:
                pass
            else:
                ref_engine = engine_root
    ref = os.path.join(tmp, "ref")
    os.mkdir(ref)
    subprocess.run(["git", "init", "-q", ref], check=True)
    sh = os.path.join(ref_engine, "loop-bootstrap", "bootstrap.sh")
    cmd = ["bash", sh, "--repo", slug]
    if b"--layout" in (read(ref_engine, "loop-bootstrap/bootstrap.sh") or b""):
        cmd += ["--layout", "1"]
    env = dict(os.environ, GH_TOKEN="", GITHUB_TOKEN="", GH_ENTERPRISE_TOKEN="", GITHUB_ENTERPRISE_TOKEN="", BOOTSTRAP_SKIP_TEAMLOG="1",
               GH_CONFIG_DIR=os.path.join(tmp, "gh"), LOOP_BOOTSTRAP_LAYOUT="")
    r = subprocess.run(cmd + [ref], env=env, capture_output=True, text=True)
    if r.returncode != 0:
        raise Unsafe("the reference build failed (exit %d): %s" % (r.returncode, r.stderr.strip()[-400:]))
    return ref


def walk(ref):
    out = {}
    for d, dirs, files in os.walk(ref):
        dirs[:] = [x for x in dirs if x != ".git"]
        for n in files:
            p = os.path.join(d, n)
            if os.path.isfile(p) and not os.path.islink(p):
                with open(p, "rb") as f:
                    out[os.path.relpath(p, ref)] = sha_bytes(f.read())
    return out


def tracked(root):
    r = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True)
    return set(r.stdout.decode(errors="replace").split("\0")) if r.returncode == 0 else set()


def build_plan(root, engine_root, slug):
    tmp = tempfile.mkdtemp(prefix="fx-migrate-")
    try:
        ref = reference_build(root, engine_root, slug, tmp)
        ref_files = walk(ref)
        legacy = b""
        t = (read(ref, "CLAUDE.md") or b"").decode(errors="replace")
        if LEGACY_START in t and LEGACY_END in t:
            legacy = (t[t.index(LEGACY_START):t.index(LEGACY_END) + len(LEGACY_END)] + "\n").encode()
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)
    man = {}
    try:
        for e in json.loads(read(root, MANIFEST) or b"{}").get("files", []):
            man[e["path"]] = e["sha256"]
    except (ValueError, AttributeError, KeyError, TypeError):
        pass
    git_files = tracked(root)
    move, keep, done, bad = [], [], 0, []
    for rel in sorted(ref_files):
        dest = l2_dest(rel)
        if rel in NOT_ENGINE or rel.startswith(NOT_ENGINE_PREFIXES) or dest is None:
            continue
        try:
            k = kind(root, rel)
        except Unsafe as e:
            bad.append(str(e))
            continue
        if k == "absent":
            continue
        if k != "file":
            keep.append({"path": rel, "why": "is a symlink or not a regular file; not followed" if k == "link" else "is not a regular file"})
            continue
        sha = sha_bytes(read(root, rel) or b"")
        if rel.startswith("scripts/") and rel.count("/") == 1 and rel[8:] in SHIM_NAMES and sha == sha_bytes(
                SHIM_TEXT.format(n=rel[8:], eng=ENGINE_REL, shims=SHIMS_JSON).encode()):
            done += 1
        elif sha not in (ref_files[rel], man.get(rel)):
            keep.append({"path": rel, "why": "differs from what the install wrote (your edit); left in place"})
        elif rel not in git_files:
            keep.append({"path": rel, "why": "not tracked by git, so git could not bring it back; left in place"})
        else:
            move.append({"path": rel, "sha": sha, "to": dest})
    if bad:
        raise Unsafe("a symlink is in the way of the engine's files; nothing was touched:\n  " + "\n  ".join(bad))
    return {"move": move, "keep": keep, "already_shimmed": done,
            "legacy_block_sha": sha_bytes(legacy) if legacy else "",
            "shims": [m["path"] for m in move if m["path"].startswith("scripts/")
                      and m["path"].count("/") == 1 and m["path"][8:] in SHIM_NAMES]}


def cmd_plan(root, engine_root, slug, out, dry_run=False):
    root = os.path.realpath(root)
    try:
        if detect_layout(root, engine_root) == 2:
            say("already layout 2; nothing to do")
            return EXIT_NOOP
        live, _ = live_runs(root)
        if live:
            say("refusing: a run is live (%s). Stop it and run again; nothing was written." % ", ".join(live))
            return EXIT_LIVE
        recover(root, apply=not dry_run)       # a preview never acts on the journal
        plan = build_plan(root, engine_root, slug)
    except Unsafe as e:
        say("refusing: %s" % e)
        return EXIT_UNSAFE
    with open(out, "w") as f:
        json.dump(plan, f)
    say("plan: %d file(s) to move to %s, %d left in place, %d shim(s) to write, %d already shimmed"
        % (len(plan["move"]), ENGINE_REL, len(plan["keep"]), len(plan["shims"]), plan["already_shimmed"]))
    for k in plan["keep"]:
        say("  left in place: %s (%s)" % (k["path"], k["why"]))
    return 0


# --- finish -------------------------------------------------------------------
HOOK_PATH = re.compile(r"(\$\{?CLAUDE_PROJECT_DIR\}?/)([A-Za-z0-9_./-]+)")


def rewrite_hooks(root, moved):
    """In .claude/settings.json point hook commands at the engine dir for every
    path that moved (whole path tokens only: scripts/x.sh.local is not scripts/x.sh),
    then drop commands that are now repeated in the same event."""
    text = root_files._read(os.path.join(root, ".claude/settings.json"), root=root)
    if text is None:
        return None, 0
    data = json.loads(text)
    moved = set(moved)
    n = 0
    for groups in (data.get("hooks") or {}).values():
        seen = set()
        emptied = []
        for g in list(groups):
            hooks = []
            dropped = False
            for h in g.get("hooks", []):
                c = h.get("command")
                if isinstance(c, str):
                    new = HOOK_PATH.sub(lambda m: m.group(1) + (ENGINE_REL + "/" if m.group(2) in moved else "") + m.group(2), c)
                    if new != c:
                        h["command"] = new
                        n += 1
                key = (g.get("matcher"), h.get("command"))
                # only the engine's commands are deduplicated; a person's own stay as they are
                if key in seen and ENGINE_REL + "/" in str(key[1]):
                    n += 1
                    dropped = True
                    continue
                seen.add(key)
                hooks.append(h)
            g["hooks"] = hooks
            if dropped and not hooks:
                emptied.append(g)
        groups[:] = [g for g in groups if g not in emptied]
    return (text, data), n


def cmd_finish(root, plan_path):
    root = os.path.realpath(root)
    plan = json.load(open(plan_path))
    saved = {}      # path -> original text, restored if anything fails
    new_rec = {}
    try:
        rec = json.load(open(os.path.join(os.path.dirname(os.path.abspath(plan_path)), "engine-install.new.json")))
        new_rec = {k: rec[k] for k in ("engine_version", "engine_commit", "source", "source_repo", "bootstrapped_at") if k in rec}
    except (OSError, ValueError, TypeError):
        pass
    moves, shims = [], []
    nmoved = 0

    def restore():
        for e in reversed(moves):
            if kind(root, e["slot"]) == "file":
                if is_shim(root, e["rel"]):
                    unlink(root, e["rel"])
                if kind(root, e["rel"]) == "absent":
                    rename(root, e["slot"], e["rel"])
        for p, t in saved.items():
            root_files._write(os.path.join(root, p), t, root)
        _clear_trash(root)

    # The plan checked this too, but the install took a while and a run may have started.
    try:
        live, checks = live_runs(root)
    except Unsafe as e:
        say("refusing: %s" % e)
        return EXIT_UNSAFE
    if live:
        say("refusing: a run started while the layout 2 copy was installed (%s). Nothing was moved and the "
            "install is still layout 1; run again once it has finished." % ", ".join(live))
        return EXIT_LIVE
    for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(s, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
    try:
        # Only files whose layout-2 copy really exists are moved; the rest stay.
        keep = list(plan["keep"])
        todo = []
        for m in plan["move"]:
            if kind(root, m["to"]) != "file":
                keep.append({"path": m["path"], "why": "its layout 2 copy is missing; left in place"})
            elif sha_bytes(read(root, m["path"]) or b"") != m["sha"] or kind(root, m["path"]) != "file":
                keep.append({"path": m["path"], "why": "changed while the migration ran; left in place"})
            else:
                todo.append(m)
        moved = [m["path"] for m in todo]
        parsed, nhooks = rewrite_hooks(root, moved)
        if parsed and nhooks:
            saved[".claude/settings.json"] = parsed[0]
            root_files.write_json_like(os.path.join(root, ".claude/settings.json"), parsed[0], parsed[1], root=root)
        legacy = "kept"
        ctext = root_files._read(os.path.join(root, "CLAUDE.md"), root=root)
        if ctext is not None and LEGACY_START in ctext:
            ok = lambda sec: sha_bytes(sec.encode()) == plan["legacy_block_sha"]
            res = root_files.block_remove(os.path.join(root, "CLAUDE.md"), LEGACY_START, LEGACY_END, accept=ok, root=root)
            if res == "removed":
                saved["CLAUDE.md"] = ctext
                legacy = "replaced by the short section"
            else:
                legacy = "edited by you; left in place"
        fail_after = int(os.environ.get("FX_MIGRATE_FAIL_AFTER", "-1"))
        kill_after = int(os.environ.get("FX_MIGRATE_KILL_AFTER", "-1"))
        journal = TRASH + "/journal.jsonl"
        for i, m in enumerate(todo):
            if i == fail_after:
                raise RuntimeError("injected failure after %d move(s)" % i)
            if i == kill_after:
                os._exit(137)
            slot = "%s/%05d" % (TRASH, i)
            e = {"rel": m["path"], "slot": slot}
            parts = journal.split("/")
            pfd = _dirfd(root, parts[:-1], make=True)
            try:
                fd = os.open(parts[-1], os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o644, dir_fd=pfd)
                os.write(fd, (json.dumps(e) + "\n").encode())
                os.fsync(fd)
                os.close(fd)
            finally:
                os.close(pfd)
            rename(root, m["path"], slot)
            moves.append(e)
        for rel in plan["shims"]:
            if any(m["path"] == rel for m in todo):
                body = SHIM_TEXT.format(n=rel[8:], eng=ENGINE_REL, shims=SHIMS_JSON).encode()
                create(root, rel, body, 0o755)
                shims.append({"path": rel, "target": ENGINE_REL + "/" + rel, "sha256": sha_bytes(body)})
        mtext = root_files._read(os.path.join(root, MANIFEST), root=root)
        if mtext:
            md = json.loads(mtext)
            md["files"] = [f for f in md["files"] if f["path"] not in set(moved)]
            if new_rec.get("engine_commit"):
                md["engine_commit"] = new_rec["engine_commit"]
            saved[MANIFEST] = mtext
            root_files._write(os.path.join(root, MANIFEST), json.dumps(md, indent=1) + "\n", root)
        if shims:
            create_or_replace(root, SHIMS_JSON, json.dumps({"schema": 1, "shims": shims}, indent=1) + "\n")
        create_or_replace(root, REPORT, report(moved, keep, shims, nhooks, legacy, plan, checks))
        itext = root_files._read(os.path.join(root, INSTALL_JSON), root=root)
        data = json.loads(itext)
        saved[INSTALL_JSON] = itext
        data.update(new_rec)        # the install record keeps its old engine_commit until this point
        data["layout"] = 2
        root_files._write(os.path.join(root, INSTALL_JSON), json.dumps(data, indent=2) + "\n", root)   # commit point
    except BaseException as e:
        restore()
        say("failed (%s); the moved files were put back and the install is still layout 1. The new copy that was just "
            "installed is still there, and CLAUDE.md and .claude/settings.json are already changed: do not commit yet, run "
            "the same command again to finish." % (e or type(e).__name__))
        return 1
    _clear_trash(root)
    dirs = set()
    for m in moved:
        parts = m.split("/")[:-1]
        dirs.update("/".join(parts[:i]) for i in range(1, len(parts) + 1))
    for d in sorted(dirs, key=len, reverse=True):     # only an empty directory goes
        rmdir_if_empty(root, d)
    say("done: %d moved, %d left in place, %d shim(s), %d hook command(s) rewritten; report: %s"
        % (len(moved), len(keep), len(shims), nhooks, REPORT))
    return 0


def create_or_replace(root, rel, text):
    root_files._write(os.path.join(root, rel), text, root)


def report(moved, keep, shims, nhooks, legacy, plan, checks=()):
    L = ["# Layout 2 migration report", "",
         "This install moved from layout 1 (engine at the project root) to layout 2 (engine in `%s/`)." % ENGINE_REL, "",
         "- moved: %d file(s) (old copy removed, new copy under `%s/`)" % (len(moved), ENGINE_REL),
         "- left in place: %d file(s), listed below with the reason" % len(keep),
         "- hook commands rewritten or merged in `.claude/settings.json`: %d" % nhooks,
         "- old CLAUDE.md engine block: %s" % legacy,
         "- forwarding shims written: %d (see `legacy-shims.json`; they print a deprecation line and are removed by the first update after the transition window)" % len(shims),
         "", "## Left in place", ""]
    L += ["- `%s`: %s" % (k["path"], k["why"]) for k in sorted(keep, key=lambda k: k["path"])] or ["- none"]
    paths = [k["path"] for k in keep]
    if any(p.startswith((".claude/agents/", ".claude/commands/")) for p in paths):
        L += ["", "An agent or command file of yours that was left in place keeps its name. The engine's own copy was installed "
              "beside it as `fx-<name>.md`, so both now exist. The engine's protocol and spawn scripts use the `fx-` copy; yours "
              "is only read if Claude Code loads it, and if both carry the same `name:` the two compete. Merge your edit into "
              "the `fx-` copy, or rename yours, then delete the one you do not want."]
    if any(p.startswith(("scripts/", "hooks/", "fx_engine/", "backend/", "templates/")) for p in paths):
        L += ["", "A script, hook or library file of yours that was left in place is no longer what the engine runs. The engine's "
              "copy is under `%s/` and `.claude/settings.json` now points at it. Your edit still sits at the old path, unused by "
              "the engine; carry it over to the engine copy (diff the two) or delete yours." % ENGINE_REL]
    L += ["", "## Checks before moving", ""] + ["- " + c for c in checks]
    L += ["", "## Moved", ""] + ["- `%s`" % p for p in sorted(moved)]
    L += ["", "## Undo", "",
          "Every file that moved was tracked by version control, so the migration is undone with it, before or after you commit it.",
          "The first command also throws away every other uncommitted change in this project: commit or copy those first.",
          "", "    git restore --source=HEAD --staged --worktree .",
          "    git clean -fd .fulcrumaxe .autonomous-team/migration-trash", ""]
    return "\n".join(L)


def main(argv):
    if len(argv) in (6, 7) and argv[1] == "plan" and (len(argv) == 6 or argv[6] == "--dry-run"):
        return cmd_plan(*argv[2:6], dry_run=len(argv) == 7)
    if len(argv) == 4 and argv[1] == "finish":
        return cmd_finish(argv[2], argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
