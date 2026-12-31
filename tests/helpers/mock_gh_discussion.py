#!/usr/bin/env python3
"""tests/helpers/mock_gh_discussion.py — offline stand-in for the one `gh`
call the Discussion readers make, plus a large-page fixture builder.

Two modes:

  make-pages DIR TOTAL LAST_BODY
      Write DIR/page-N.json (100 comment nodes per page) holding TOTAL
      comments. Every comment but the last is a ~2.5 KB filler with no
      `planned_prs:` line, so a 100-comment page is ~260 KB of JSON - over
      Linux's 128 KiB cap on one environment string. The last comment's body
      is LAST_BODY and its databaseId is 1000 + TOTAL.

  (anything else) - act as `gh`. Only `gh api graphql -f query=...` is
      understood. `after:"cursor-N"` in the query selects page N+1 of
      $MOCK_PAGES_DIR. With `--jq` the discussion object is printed, without
      it the full {"data": {"repository": {"discussion": ...}}} response, the
      same as the real gh.

      MOCK_FAIL_PAGE=N     page N: no output, exit 1
      MOCK_BAD_PAGE=N      page N: prints text that is not JSON
      MOCK_NULL_CURSOR=1   hasNextPage true but endCursor null on every page
      MOCK_DISC_ID / MOCK_DISC_BODY   the Discussion's id and body
      MOCK_GH_LOG          file each query is appended to

Only used by tests; it never talks to the network.
"""

import json
import os
import re
import sys


def make_pages(dest, total, last_body):
    pad = "lorem ipsum dolor sit amet " * 95
    nodes = []
    for i in range(total - 1):
        nodes.append({
            "databaseId": 1000 + i + 1,
            "body": "filler %d %s" % (i, pad),
            "author": {"login": "someone"},
            "createdAt": "2026-09-01T00:00:00Z",
            "url": "u%d" % i,
        })
    nodes.append({
        "databaseId": 1000 + total,
        "body": last_body,
        "author": {"login": "mock-bot"},
        "createdAt": "2026-09-24T21:00:00Z",
        "url": "ulast",
    })
    os.makedirs(dest, exist_ok=True)
    for n in range(0, total, 100):
        with open(os.path.join(dest, "page-%d.json" % (n // 100 + 1)), "w") as fh:
            json.dump(nodes[n:n + 100], fh)


def mock_gh(argv):
    query = ""
    for i, a in enumerate(argv):
        if a == "-f" and i + 1 < len(argv) and argv[i + 1].startswith("query="):
            query = argv[i + 1][len("query="):]
    log = os.environ.get("MOCK_GH_LOG")
    if log:
        with open(log, "a") as fh:
            fh.write(query + "\n")
    pages_dir = os.environ["MOCK_PAGES_DIR"]
    total = len([f for f in os.listdir(pages_dir) if f.startswith("page-")])
    m = re.search(r'after:\s*"cursor-(\d+)"', query)
    page = int(m.group(1)) + 1 if m else 1
    if os.environ.get("MOCK_FAIL_PAGE") == str(page):
        return 1
    if os.environ.get("MOCK_BAD_PAGE") == str(page):
        print("this is not json")
        return 0
    with open(os.path.join(pages_dir, "page-%d.json" % page)) as fh:
        nodes = json.load(fh)
    info = {"hasNextPage": page < total, "endCursor": "cursor-%d" % page}
    if os.environ.get("MOCK_NULL_CURSOR") == "1":
        info = {"hasNextPage": True, "endCursor": None}
    disc = {
        "id": os.environ.get("MOCK_DISC_ID", "D_kwMockDisc"),
        "body": os.environ.get("MOCK_DISC_BODY", ""),
        "comments": {"pageInfo": info, "nodes": nodes},
    }
    if "--jq" in argv:
        print(json.dumps(disc))
    else:
        print(json.dumps({"data": {"repository": {"discussion": disc}}}))
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "make-pages":
        make_pages(sys.argv[2], int(sys.argv[3]), sys.argv[4])
        sys.exit(0)
    sys.exit(mock_gh(sys.argv[1:]))
