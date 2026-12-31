#!/usr/bin/env python3
"""scripts/lib/read_discussion.py — read one Discussion, every comment page.

    python3 scripts/lib/read_discussion.py <number> [--with-authors] [--repo OWNER/NAME]

Prints ONE JSON document on stdout, the shape the post-merge hook already
uses for a single page:

    {"id": ..., "body": ..., "complete": true|false,
     "comments": {"nodes": [...all pages...], "pageInfo": {...}}}

Why this exists: three callers (scripts/post-merge-hook.sh,
scripts/lib/resolve-spec-text.sh, scripts/lib/planned-prs-gate.sh) each paged
comments their own way, and two of them handed a whole page of JSON to python
through an environment variable. Linux caps ONE environment string at 128 KiB
(MAX_ARG_STRLEN), and a page of 100 real comments is 300+ KB, so the exec
failed with E2BIG on every long Discussion. The pages here are merged in this
process's memory and leave it only on stdout, so no Discussion text ever
passes through argv or the environment.

`complete` is the fail-safe signal. It is true only when the last page
reported hasNextPage false. A failed page (gh exits non-zero, or prints
nothing), a page that will not parse, a missing discussion, a repeated or null
cursor, or the page cap all give complete false, and in that case
comments.pageInfo.hasNextPage is forced to true as well, so a consumer that
only knows the old hasNextPage check still sees an incomplete read. A consumer
that reads nothing at all (this script crashed) has no `complete: true`
either, which is also "incomplete".

Exit status: 0 whenever a document was printed (complete or not — read the
flag), 2 for a usage error.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

PAGE_SIZE = 100
MAX_PAGES = 50
GH_TIMEOUT_SECONDS = 120


def _resolve_discussion_repo():
    """Discussion-plane slug, from the same bash resolver post-merge-hook.sh uses."""
    lib = Path(__file__).resolve().parent / "repo-resolve.sh"
    try:
        proc = subprocess.run(
            ["bash", "-c", 'source "$1" && _resolve_discussion_repo', "_", str(lib)],
            capture_output=True,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return proc.stdout.strip() if proc.returncode == 0 else ""


def _query(owner, name, number, cursor, with_authors):
    after = ', after:"%s"' % cursor if cursor else ""
    fields = "body author { login } createdAt url" if with_authors else "body"
    return (
        'query { repository(owner:"%s", name:"%s") { discussion(number:%d) '
        "{ title id body comments(first:%d%s) { pageInfo { hasNextPage endCursor } "
        "nodes { %s } } } } }" % (owner, name, number, PAGE_SIZE, after, fields)
    )


def _fetch_page(query):
    """One page as a dict, or None on any failure (never raises)."""
    try:
        proc = subprocess.run(
            [
                "gh", "api", "graphql", "-f", "query=" + query,
                "--jq", ".data.repository.discussion",
            ],
            capture_output=True,
            text=True,
            timeout=GH_TIMEOUT_SECONDS,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        page = json.loads(proc.stdout)
    except ValueError:
        return None
    if not isinstance(page, dict):
        return None
    comments = page.get("comments")
    if not isinstance(comments, dict) or not isinstance(comments.get("nodes"), list):
        return None
    if not isinstance(comments.get("pageInfo"), dict):
        return None
    return page


def read_discussion(owner, name, number, with_authors=False):
    doc = None
    cursor = ""
    seen = set()
    complete = False
    for page_no in range(1, MAX_PAGES + 1):
        page = _fetch_page(_query(owner, name, number, cursor, with_authors))
        if page is None:
            sys.stderr.write(
                "read_discussion: page %d of discussion #%d failed to load or parse\n"
                % (page_no, number)
            )
            break
        if doc is None:
            doc = page
        else:
            doc["comments"]["nodes"].extend(page["comments"]["nodes"])
            doc["comments"]["pageInfo"] = page["comments"]["pageInfo"]
        info = page["comments"]["pageInfo"]
        if not info.get("hasNextPage"):
            complete = True
            break
        cursor = info.get("endCursor")
        if not isinstance(cursor, str) or not cursor or cursor in seen:
            sys.stderr.write(
                "read_discussion: discussion #%d reports more comments but no usable cursor\n"
                % number
            )
            break
        seen.add(cursor)
    else:
        sys.stderr.write(
            "read_discussion: discussion #%d has more than %d comments - stopped paging\n"
            % (number, MAX_PAGES * PAGE_SIZE)
        )

    if doc is None:
        doc = {"id": "", "title": "", "body": "", "comments": {"nodes": [], "pageInfo": {}}}
        doc["fetched"] = False
    else:
        doc["fetched"] = True
    if not complete:
        doc["comments"]["pageInfo"] = dict(doc["comments"]["pageInfo"], hasNextPage=True)
    doc["complete"] = complete
    return doc


def main(argv):
    args = list(argv)
    with_authors = "--with-authors" in args
    if with_authors:
        args.remove("--with-authors")
    repo = ""
    if "--repo" in args:
        i = args.index("--repo")
        repo = args[i + 1] if i + 1 < len(args) else ""
        del args[i : i + 2]
    if len(args) != 1 or not re.fullmatch(r"[0-9]+", args[0]):
        sys.stderr.write(
            "usage: read_discussion.py <number> [--with-authors] [--repo OWNER/NAME]\n"
        )
        return 2
    repo = repo or _resolve_discussion_repo()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        sys.stderr.write("read_discussion: could not resolve a valid OWNER/NAME repo\n")
        return 2
    owner, name = repo.split("/", 1)
    doc = read_discussion(owner, name, int(args[0]), with_authors)
    sys.stdout.write(json.dumps(doc))
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
