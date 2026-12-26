#!/usr/bin/env python3
"""publish-discussions.py — the Team Lead's side of a new Discussion.

An agent in a worktree may not create a Discussion. It writes the text to files:

    .discussion-outbox/new/<short-name>/title       one line
    .discussion-outbox/new/<short-name>/category    a category name in the plans repo
    .discussion-outbox/new/<short-name>/body.md     first line: <!-- STATUS:... SINCE:... -->

The Team Lead reads them and publishes from the project's main checkout:

    python3 scripts/publish-discussions.py list              every unposted outbox file
    python3 scripts/publish-discussions.py publish <folder>  create that one Discussion
    python3 scripts/publish-discussions.py ready <number>    after the person's yes
    python3 scripts/publish-discussions.py post <number> <file>
                                    a waiting comment.md or body.md, on an existing one

A new Discussion is always published as DISCUSSING, whatever the file says. `ready`
is the separate step that records the yes in the Discussion and sets SPEC_READY.
The spawn gate reads the status line and cannot tell who set it.

The repository is always the plans repo named in the project's config files
(discussion_repo, else repo), never the code repo. The project is found the way
every engine script finds it, so FX_PROJECT_ROOT applies.
The text reaches gh as arguments read from the files; no shell sees it.
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ENGINE_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ENGINE_ROOT))

from fx_engine import fx_paths  # noqa: E402
from fx_engine.discussion_status import (  # noqa: E402
    body_may_be_rewritten,
    extract_blocked_by,
    extract_status_anchored,
    read_marker,
    set_status_anchored,
)
from fx_engine.discussion_outbox import (  # noqa: E402
    MAX_BYTES,
    OUTBOX_DIRNAME,
    SENT_DIRNAME,
    _operate_maybe_on,
)

NEW_DIRNAME = "new"
NEW_FILES = ("title", "category", "body.md")
NEW_PHASES = ("DISCUSSING", "SPEC_READY")
WAITING_MARKER = "waiting"  # not ignored by git, so a worktree holding private text is not "unchanged"

_LOOKUP = (
    "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){id "
    "discussionCategories(first:25){nodes{id name}} "
    "discussions(first:100,states:OPEN,orderBy:{field:CREATED_AT,direction:DESC}){nodes{number title url}}}}"
)
_CREATE = (
    "mutation($repoId:ID!,$catId:ID!,$title:String!,$body:String!){createDiscussion(input:"
    "{repositoryId:$repoId,categoryId:$catId,title:$title,body:$body}){discussion{number url}}}"
)
_ONE = "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){discussion(number:%d){id body url}}}"
_COMMENT = (
    "mutation($id:ID!,$body:String!){addDiscussionComment(input:{discussionId:$id,body:$body}){comment{url}}}"
)
_UPDATE = "mutation($id:ID!,$body:String!){updateDiscussion(input:{discussionId:$id,body:$body}){discussion{url}}}"


class Refused(Exception):
    pass


def _git(root: Path, *args: str) -> str:
    done = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, timeout=20)
    return done.stdout if done.returncode == 0 else ""


def checkouts(root: Path) -> list[Path]:
    """The project's checkout and every worktree of it."""
    found = [root]
    for line in _git(root, "worktree", "list", "--porcelain").splitlines():
        if line.startswith("worktree "):
            path = Path(line[len("worktree "):])
            if path.is_dir() and path.resolve() != root.resolve():
                found.append(path)
    return found


def unposted(root: Path) -> tuple[list[Path], list[Path]]:
    """(folders for new Discussions, everything else still in an outbox)."""
    new, other = [], []
    for checkout in checkouts(root):
        outbox = checkout / OUTBOX_DIRNAME
        if outbox.is_symlink() or not outbox.is_dir():
            continue
        for entry in sorted(outbox.iterdir()):
            if entry.name in (SENT_DIRNAME, WAITING_MARKER):
                continue
            if entry.name == NEW_DIRNAME and entry.is_dir() and not entry.is_symlink():
                for folder in sorted(entry.iterdir()):
                    (new if folder.is_dir() and not folder.is_symlink() else other).append(folder)
            else:
                other.append(entry)
    return new, other


def plans_repo(root: Path) -> str:
    """The plans repo from config.json and project.json; they may not disagree."""
    named = {}
    for filename in ("config.json", "project.json"):
        path = root / ".autonomous-team" / filename
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            continue
        except (OSError, ValueError) as exc:
            raise Refused(f"cannot read {path}: {exc}") from exc
        if not isinstance(data, dict):
            raise Refused(f"{path} is not a JSON object")
        value = data.get("discussion_repo") or data.get("repo")
        if isinstance(value, str) and value.strip():
            named[filename] = value.strip()
    if len(set(named.values())) > 1:
        raise Refused(f"config.json and project.json name different plans repos: {named}")
    repo = next(iter(named.values()), "")
    if repo.count("/") != 1 or not all(repo.split("/")):
        raise Refused(
            'no plans repo: set "discussion_repo" (or "repo") to owner/name in .autonomous-team/config.json'
        )
    return repo


def _read(path: Path) -> str:
    if path.is_symlink() or not path.is_file():
        raise Refused(f"{path} is missing or is not a plain file")
    if path.stat().st_size > MAX_BYTES:
        raise Refused(f"{path} is larger than {MAX_BYTES} bytes")
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        raise Refused(f"cannot read {path}: {exc}") from exc


def _graphql(query: str, **variables: str) -> dict:
    args = ["gh", "api", "graphql", "-f", f"query={query}"]
    for key, value in variables.items():
        args += ["-f", f"{key}={value}"]  # -f: a plain string, never read as a file or a number
    done = subprocess.run(args, capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise Refused(f"gh failed: {(done.stderr or done.stdout).strip()[:400]}")
    try:
        data = json.loads(done.stdout)
    except ValueError as exc:
        raise Refused("gh did not answer with JSON") from exc
    if data.get("errors") or not data.get("data"):
        raise Refused(f"GitHub refused: {json.dumps(data.get('errors'))[:400]}")
    return data["data"]


def _require_main_checkout() -> None:
    here = Path.cwd()
    if _git(here, "rev-parse", "--absolute-git-dir").strip() != \
            _git(here, "rev-parse", "--path-format=absolute", "--git-common-dir").strip():
        raise Refused("this is the Team Lead's step: run it from the project's main checkout, not a worktree")


def mark_ready(root: Path, number_arg: str) -> None:
    """The person said yes: note that in the Discussion, then set SPEC_READY."""
    _require_main_checkout()
    if not (number_arg.isascii() and number_arg.isdigit()):
        raise Refused(f"{number_arg!r} is not a Discussion number")
    if _operate_maybe_on(root):
        raise Refused("cloud_bridge.operate is on: a Spec is marked ready through the cloud, not here")
    repo = plans_repo(root)
    owner, name = repo.split("/")
    found = (_graphql(_ONE % int(number_arg), owner=owner, name=name).get("repository") or {}).get("discussion")
    if not found:
        raise Refused(f"cannot see D#{number_arg} in {repo}")
    status = extract_status_anchored(found["body"])
    if status == "SPEC_READY":
        print(f"D#{number_arg} is already SPEC_READY. Nothing changed.")
        return
    if status != "DISCUSSING":
        raise Refused(f"D#{number_arg} has status {status}; only a DISCUSSING one can be marked ready")
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    note = f"The person agreed to this Spec. Marked ready by the Team Lead at {now}."
    _graphql(_COMMENT, id=found["id"], body=note)  # first: no ready status without the record
    _graphql(_UPDATE, id=found["id"], body=set_status_anchored(found["body"], "SPEC_READY", now_iso=now))
    print(f"D#{number_arg} is SPEC_READY: {found['url']}")


def publish(root: Path, folder_arg: str) -> None:
    _require_main_checkout()

    folder = Path(folder_arg)
    if folder.is_symlink():
        raise Refused(f"{folder} is a link")
    folder = folder.resolve()
    waiting = [p.resolve() for p in unposted(root)[0]]
    if folder not in waiting:
        raise Refused(f"{folder} is not a waiting {OUTBOX_DIRNAME}/{NEW_DIRNAME}/ folder of this project")

    title, category, body = (_read(folder / name) for name in NEW_FILES)
    title, category = title.strip(), category.strip()
    if not title or "\n" in title or len(title) > 256:
        raise Refused(f"{folder / 'title'} must hold one line of at most 256 characters")
    phase = read_marker(body)[0]
    if phase not in NEW_PHASES:
        raise Refused(f"the first line of {folder / 'body.md'} must be <!-- STATUS:... SINCE:... --> "
                      f"with one of {', '.join(NEW_PHASES)}")
    # Never ready on publish: the person has not seen it yet.
    first, newline, rest = body.partition("\n")
    body = first.replace("STATUS:SPEC_READY", "STATUS:DISCUSSING", 1) + newline + rest
    if extract_status_anchored(body) != "DISCUSSING":
        raise Refused(f"cannot publish {folder / 'body.md'} as DISCUSSING; fix its first line")

    repo = plans_repo(root)
    owner, name = repo.split("/")
    found = _graphql(_LOOKUP, owner=owner, name=name).get("repository")
    if not found:
        raise Refused(f"cannot see {repo}")
    categories = {node["name"].lower(): node["id"] for node in found["discussionCategories"]["nodes"]}
    if category.lower() not in categories:
        raise Refused(f"{repo} has no category {category!r}; it has: {', '.join(sorted(categories))}")
    for open_one in found["discussions"]["nodes"]:
        if open_one["title"] == title:
            raise Refused(f"already published as D#{open_one['number']} ({open_one['url']}); "
                          f"move {folder} away if that is this text")

    made = _graphql(_CREATE, repoId=found["id"], catId=categories[category.lower()],
                    title=title, body=body)["createDiscussion"]["discussion"]
    print(f"Published D#{made['number']} in {repo}: {made['url']}")
    print("It is DISCUSSING. Show it to the person. After their yes: "
          f"python3 {Path(__file__).resolve()} ready {made['number']}")
    for copy in next(group for group in same_drafts(waiting) if folder in group):
        _put_away(copy, f"new-{made['number']}")


def _put_away(path: Path, label: str) -> None:
    """Move a posted file or folder into its outbox's sent/ folder."""
    outbox = path.parent.parent if path.parent.name == NEW_DIRNAME else path.parent
    sent = outbox / SENT_DIRNAME
    try:
        sent.mkdir(exist_ok=True)
        if sent.is_symlink():
            raise OSError("sent/ is a link")
        path.rename(sent / f"{label}-{time.time_ns()}")
    except OSError as exc:
        print(f"WARNING: could not move {path} to {sent} ({exc}); remove it yourself.", file=sys.stderr)


def same_drafts(folders: list[Path]) -> list[list[Path]]:
    """The waiting folders, those holding the same text together (a copy made by hand)."""
    groups: dict = {}
    for folder in folders:
        try:
            key = tuple(_read(folder / name).strip() for name in NEW_FILES)
        except Refused:
            key = (str(folder),)
        groups.setdefault(key, []).append(folder)
    return list(groups.values())


def post(root: Path, number_arg: str, file_arg: str) -> None:
    """Put a waiting comment.md or body.md on an existing Discussion."""
    _require_main_checkout()
    if not (number_arg.isascii() and number_arg.isdigit()):
        raise Refused(f"{number_arg!r} is not a Discussion number")
    path = Path(file_arg)
    if path.is_symlink():
        raise Refused(f"{path} is a link")
    path = path.resolve()
    if path not in [p.resolve() for p in unposted(root)[1] if not p.is_symlink()] or path.name not in ("comment.md", "body.md"):
        raise Refused(f"{path} is not a waiting {OUTBOX_DIRNAME} comment.md or body.md of this project")
    text = _read(path)
    repo = plans_repo(root)
    owner, name = repo.split("/")
    query = _ONE.replace("body url", "body url title lastEditedAt") % int(number_arg)
    found = (_graphql(query, owner=owner, name=name).get("repository") or {}).get("discussion")
    if not found:
        raise Refused(f"cannot see D#{number_arg} in {repo}")
    # Said before anything is written, so that a wrong number is noticed.
    print(f"D#{number_arg} is {found.get('title')!r}", flush=True)
    if path.name == "comment.md":
        _graphql(_COMMENT, id=found["id"], body=text)
    else:
        if not body_may_be_rewritten(found["body"]):
            raise Refused(f"D#{number_arg} is not DISCUSSING or CONSENSUS; ask the person before changing its body")
        edited = found.get("lastEditedAt")
        if edited and datetime.fromisoformat(edited.replace("Z", "+00:00")).timestamp() > path.stat().st_mtime:
            raise Refused(f"D#{number_arg} was edited after {path} was written; ask the person")
        first, newline, rest = text.partition("\n")
        phase, blocked = read_marker(first)
        if phase not in NEW_PHASES:
            raise Refused(f"the first line of {path} must be <!-- STATUS:... SINCE:... -->")
        if extract_blocked_by(found["body"]) and not blocked:
            raise Refused(f"D#{number_arg} is BLOCKED-BY something and the new first line drops that")
        body = first.replace("STATUS:SPEC_READY", "STATUS:DISCUSSING", 1) + newline + rest
        if extract_status_anchored(body) != "DISCUSSING":
            raise Refused(f"cannot post {path} as DISCUSSING; fix its first line")
        _graphql(_UPDATE, id=found["id"], body=body)
    print(f"Posted {path.name} on D#{number_arg}: {found['url']}")
    _put_away(path, f"{path.stem}-{number_arg}")


def show(root: Path) -> None:
    new, other = unposted(root)
    linked = [checkout / OUTBOX_DIRNAME for checkout in checkouts(root)]
    for outbox in linked:
        if outbox.is_symlink():
            print(f"Skipped, because it is a link: {str(outbox)!r}")
    if not new and not other:
        print("No unposted Discussion text.")
        return
    drafts = same_drafts(new)
    print(f"Unposted Discussion text ({len(drafts) + len(other)}):")
    for first, *copies in drafts:
        note = f" (the same text is also in {len(copies)} other folder(s))" if copies else ""
        print(f"  new Discussion, waiting for you to read and publish: {str(first)!r}{note}")
    for path in other:
        print(f"  NOT POSTED (for an existing Discussion): {str(path)!r}")


def main(argv: list[str]) -> int:
    try:
        root = Path(fx_paths.require_project_root())
        if argv == ["list"]:
            show(root)
        elif len(argv) == 2 and argv[0] == "publish":
            publish(root, argv[1])
        elif len(argv) == 2 and argv[0] == "ready":
            mark_ready(root, argv[1])
        elif len(argv) == 3 and argv[0] == "post":
            post(root, argv[1], argv[2])
        else:
            print("usage: publish-discussions.py list | publish <folder> | ready <number> | post <number> <file>",
                  file=sys.stderr)
            return 2
    except Refused as exc:
        print(f"Refused: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001 — say what broke, never pass as published
        print(f"publish-discussions failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
