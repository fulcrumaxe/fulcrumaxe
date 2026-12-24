#!/usr/bin/env python3
"""publish-discussions.py — the Team Lead's side of a new Discussion.

An agent in a worktree may not create a Discussion. It writes the text to files:

    .discussion-outbox/new/<short-name>/title       one line
    .discussion-outbox/new/<short-name>/category    a category name in the plans repo
    .discussion-outbox/new/<short-name>/body.md     first line: <!-- STATUS:... SINCE:... -->

The Team Lead reads them and publishes from the project's main checkout:

    python3 scripts/publish-discussions.py list              every unposted outbox file
    python3 scripts/publish-discussions.py publish <folder>  create that one Discussion

The repository is always the plans repo named by the project's config
(discussion_repo, else repo), never the code repo or an environment variable.
The text reaches gh as arguments read from the files; no shell sees it.
"""
from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ENGINE_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ENGINE_ROOT))

from fx_engine import fx_paths  # noqa: E402
from fx_engine.discussion_outbox import (  # noqa: E402
    MAX_BYTES,
    OUTBOX_DIRNAME,
    SENT_DIRNAME,
    _operate_maybe_on,
    _parse_status_line,
)

NEW_DIRNAME = "new"
NEW_FILES = ("title", "category", "body.md")
NEW_PHASES = ("DISCUSSING", "SPEC_READY")

_LOOKUP = (
    "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){id "
    "discussionCategories(first:25){nodes{id name}} "
    "discussions(first:100,states:OPEN,orderBy:{field:CREATED_AT,direction:DESC}){nodes{number title url}}}}"
)
_CREATE = (
    "mutation($repoId:ID!,$catId:ID!,$title:String!,$body:String!){createDiscussion(input:"
    "{repositoryId:$repoId,categoryId:$catId,title:$title,body:$body}){discussion{number url}}}"
)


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
        if not outbox.is_dir():
            continue
        for entry in sorted(outbox.iterdir()):
            if entry.name == SENT_DIRNAME:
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


def publish(root: Path, folder_arg: str) -> None:
    here = Path.cwd()
    if _git(here, "rev-parse", "--absolute-git-dir").strip() != \
            _git(here, "rev-parse", "--path-format=absolute", "--git-common-dir").strip():
        raise Refused("publishing is the Team Lead's step: run it from the project's main checkout, not a worktree")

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
    phase = _parse_status_line((body.splitlines() or [""])[0])[0]
    if phase not in NEW_PHASES:
        raise Refused(f"the first line of {folder / 'body.md'} must be <!-- STATUS:... SINCE:... --> "
                      f"with one of {', '.join(NEW_PHASES)}")
    if phase != "DISCUSSING" and _operate_maybe_on(root):
        raise Refused("cloud_bridge.operate is on, so a Spec is not published as ready: publish it as "
                      "DISCUSSING and have the project-manager mark it SPEC_READY through the cloud")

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
    print("Show it to the person and wait for their yes before starting an executor.")
    sent = folder.parent.parent / SENT_DIRNAME
    try:
        sent.mkdir(exist_ok=True)
        if sent.is_symlink():
            raise OSError("sent/ is a link")
        folder.rename(sent / f"new-{made['number']}-{int(time.time())}")
    except OSError as exc:
        print(f"WARNING: could not move {folder} to {sent} ({exc}); remove it yourself.", file=sys.stderr)


def show(root: Path) -> None:
    new, other = unposted(root)
    if not new and not other:
        print("No unposted Discussion text.")
        return
    print(f"Unposted Discussion text ({len(new) + len(other)}):")
    for folder in new:
        print(f"  new Discussion, waiting for you to read and publish: {folder}")
    for path in other:
        print(f"  NOT POSTED (for an existing Discussion): {path}")


def main(argv: list[str]) -> int:
    try:
        root = Path(fx_paths.require_project_root())
        if argv == ["list"]:
            show(root)
        elif len(argv) == 2 and argv[0] == "publish":
            publish(root, argv[1])
        else:
            print("usage: publish-discussions.py list | publish <folder>", file=sys.stderr)
            return 2
    except Refused as exc:
        print(f"Not published: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001 — say what broke, never pass as published
        print(f"publish-discussions failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
