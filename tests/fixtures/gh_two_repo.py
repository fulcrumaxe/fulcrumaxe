#!/usr/bin/env python3
"""gh stand-in for tests/test_two_repo_merge.sh: pull requests of acme/code live in
a JSON file and in the local bare repository. Every call is logged; a call it
does not know fails."""
import json
import os
import subprocess
import sys

args = sys.argv[1:]
state_path = os.environ["GH_STATE"]
repos_dir = os.environ["SSH_REPOS"]
CODE_SLUG = "acme/code"


def log(tag):
    with open(state_path + ".log", "a") as fh:
        fh.write(tag + " " + " ".join(args).replace("\n", " ")[:400] + "\n")


log("CALL")
try:
    with open(state_path) as fh:
        st = json.load(fh)
except (OSError, ValueError):
    st = {"prs": {}}


def save():
    with open(state_path, "w") as fh:
        json.dump(st, fh)


def opt(*names):
    for i, a in enumerate(args):
        if a in names and i + 1 < len(args):
            return args[i + 1]
        for n in names:
            if a.startswith(n + "="):
                return a[len(n) + 1:]
    return None


def emit(data, raw=False):
    flt = opt("--jq", "-q")
    if flt:
        done = subprocess.run(["jq", "-r", flt], input=json.dumps(data), capture_output=True, text=True)
        sys.stdout.write(done.stdout)
        sys.stderr.write(done.stderr)
        sys.exit(done.returncode)
    print(data if raw else json.dumps(data))
    sys.exit(0)


def unhandled():
    log("UNHANDLED")
    sys.stderr.write("gh stand-in: unhandled: " + " ".join(args)[:200] + "\n")
    sys.exit(1)


def git(*a):
    return subprocess.run(["git", "--git-dir", os.path.join(repos_dir, "code.git"), *a],
                          capture_output=True, text=True)


def sha(ref):
    return git("rev-parse", "--verify", ref).stdout.strip()


def pr_obj(n):
    p = st["prs"][str(n)]
    head = sha("refs/pull/%s/head" % n)
    files = git("diff", "--name-only", "%s...%s" % (p["baseoid"], head)).stdout.split()
    merged = p["state"] == "MERGED"
    return {"number": int(n), "title": p["title"], "body": p["body"], "state": p["state"], "isDraft": False,
            "headRefName": p["head"], "baseRefName": "main", "headRefOid": head, "baseRefOid": p["baseoid"],
            "author": {"login": "example-bot", "id": "U_bot", "is_bot": False},
            "labels": [{"name": x, "color": "0E8A16"} for x in p["labels"]],
            "files": [{"path": f, "additions": 1, "deletions": 0, "changeType": "ADDED"} for f in files],
            "changedFiles": len(files), "additions": len(files), "deletions": 0,
            "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "merged": merged,
            "mergedAt": "2026-01-01T12:00:00Z" if merged else None,
            "mergeCommit": {"oid": p.get("mergeoid")} if merged else None,
            "url": "https://example.invalid/pr/%s" % n, "isCrossRepository": False,
            "headRepositoryOwner": {"login": "acme"}, "createdAt": "2026-01-01T11:00:00Z",
            "updatedAt": "2026-01-01T11:00:00Z", "closingIssuesReferences": [], "comments": [], "reviews": [],
            "statusCheckRollup": [{"__typename": "CheckRun", "name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS"}]}


def rest_pr(n):
    o = pr_obj(n)
    return {"number": int(n), "state": "open" if o["state"] == "OPEN" else "closed", "title": o["title"],
            "body": o["body"], "merged": o["merged"], "merged_at": o["mergedAt"],
            "merge_commit_sha": (o["mergeCommit"] or {}).get("oid"), "draft": False, "mergeable": True,
            "mergeable_state": "clean", "labels": o["labels"],
            "user": {"login": "example-bot", "node_id": "U_bot", "type": "User"}, "author_association": "OWNER",
            "changed_files": o["changedFiles"], "html_url": o["url"],
            "head": {"sha": o["headRefOid"], "ref": o["headRefName"], "repo": {"full_name": CODE_SLUG}},
            "base": {"sha": o["baseRefOid"], "ref": "main", "repo": {"full_name": CODE_SLUG}}}


def merge(n):
    p = st["prs"][str(n)]
    base, head = sha("refs/heads/main"), sha("refs/pull/%s/head" % n)
    tree = git("merge-tree", "--write-tree", base, head).stdout.split()[0]
    new = git("commit-tree", tree, "-p", base, "-m", "%s (#%s)" % (p["title"], n)).stdout.strip()
    git("update-ref", "refs/heads/main", new)
    p.update(state="MERGED", mergeoid=new)
    save()
    return new


if args[:2] == ["auth", "status"]:
    emit("Logged in to github.com account example-bot", raw=True)
if args[:2] == ["auth", "token"]:
    emit("faketoken", raw=True)
if args[:1] == ["label"]:
    sys.exit(0)
if args[:2] == ["repo", "view"]:
    emit({"defaultBranchRef": {"name": "main"}, "nameWithOwner": opt("--repo", "-R") or "acme/plans"})
if args[:1] == ["issue"]:
    if args[1] == "list":
        emit([])
    if args[1] == "create":
        emit("https://example.invalid/issues/1", raw=True)
    sys.exit(0)

if args[:1] == ["pr"]:
    repo = opt("--repo", "-R") or ""
    sub = args[1]
    if sub == "list":
        emit([pr_obj(n) for n, p in st["prs"].items() if p["state"] == "OPEN"] if repo == CODE_SLUG else [])
    n = next((a for a in args[2:] if a.isdigit()), None)
    if repo != CODE_SLUG or n not in st["prs"]:
        sys.stderr.write("GraphQL: Could not resolve to a PullRequest\n")
        sys.exit(1)
    if sub == "view":
        emit(pr_obj(n))
    if sub == "diff":
        o = pr_obj(n)
        if "--name-only" in args:
            print("\n".join(f["path"] for f in o["files"]))
        else:
            print(git("diff", "%s...%s" % (o["baseRefOid"], o["headRefOid"])).stdout)
        sys.exit(0)
    if sub == "checks":
        emit("ci\tpass\t1s\thttps://example.invalid/run", raw=True)
    if sub in ("edit", "comment"):
        sys.exit(0)
    if sub == "merge":
        merge(n)
        sys.exit(0)
    unhandled()

if args[:1] != ["api"]:
    unhandled()

path = next((a for a in args[1:] if a.startswith(("repos/", "users/")) or a in ("user", "graphql", "rate_limit")), "")
if path == "user" or path.startswith("users/"):
    emit({"login": "example-bot", "node_id": "U_bot", "id": 1, "type": "User"})
if path == "rate_limit":
    left = {"remaining": 5000, "limit": 5000, "reset": 0}
    emit({"resources": {"core": left, "graphql": left}, "rate": left})
method = (opt("-X", "--method") or "GET").upper()
if path.startswith("repos/"):
    full = "/".join(path.split("?")[0].split("/")[1:3])
    rest = path.split("?")[0].split("/")[3:]
    if not rest:
        emit({"full_name": full, "permissions": {"push": True, "admin": True}, "has_discussions": True,
              "default_branch": "main", "private": True, "visibility": "private",
              "owner": {"login": "acme", "type": "Organization"}})
    if rest[0] == "collaborators":
        emit([{"login": "example-bot", "node_id": "U_bot", "permissions": {"push": True}}])
    if full == CODE_SLUG and rest[0] in ("pulls", "issues") and len(rest) > 1 and rest[1] in st["prs"]:
        n = rest[1]
        p = st["prs"][n]
        if len(rest) == 2:
            emit(rest_pr(n))
        if rest[2] == "files":
            emit([{"filename": f["path"], "status": "added", "additions": 1, "deletions": 0, "changes": 1}
                  for f in pr_obj(n)["files"]])
        if rest[2] == "merge" and method == "PUT":
            emit({"merged": True, "sha": merge(n)})
        if rest[2] == "labels":
            emit([{"name": x} for x in p["labels"]])
        if rest[2] == "commits":
            emit([{"sha": pr_obj(n)["headRefOid"],
                   "commit": {"message": p["title"], "committer": {"date": "2026-01-01T11:00:00Z"}}}])
        if rest[2] == "timeline":
            # As on GitHub, each label the PR carries left a 'labeled' event.
            emit([{"event": "labeled", "id": 100 + i, "created_at": "2026-01-01T12:00:00Z", "label": {"name": x}}
                  for i, x in enumerate(p["labels"])])
        if rest[2] in ("comments", "reviews", "events"):
            emit([])
    if rest == ["pulls"]:
        emit([rest_pr(n) for n, p in st["prs"].items() if p["state"] == "OPEN"] if full == CODE_SLUG else [])
    if rest[0] == "commits" and len(rest) > 2:
        if rest[2] == "check-runs":
            emit({"total_count": 1, "check_runs": [{"name": "ci", "status": "completed", "conclusion": "success",
                                                    "app": {"slug": "github-actions"}}]})
        emit({"state": "success", "statuses": [], "total_count": 0} if rest[2] == "status" else [])
    # The code repository's own CI: one workflow, its run finished and green.
    if rest[:2] == ["actions", "workflows"]:
        emit({"total_count": 1, "workflows": [{"name": "ci", "state": "active", "path": ".github/workflows/ci.yml"}]})
    if rest[:2] == ["actions", "runs"]:
        emit({"total_count": 1, "workflow_runs": [{"name": "ci", "status": "completed", "conclusion": "success"}]})
    if rest[0] == "rules":
        emit([])
    if rest[0] in ("contents", "actions"):
        if "-i" in args:
            print('HTTP/2.0 404 Not Found\n\n{"message": "Not Found"}')
        sys.stderr.write("gh: Not Found (HTTP 404)\n")
        sys.exit(1)
    if full == CODE_SLUG and rest[0] == "branches" and len(rest) > 1:
        emit({"name": rest[1], "commit": {"sha": sha("refs/heads/" + rest[1])}})
    if rest[:1] == ["git"] and method == "DELETE":
        sys.exit(0)
    unhandled()

if path == "graphql":
    q = " ".join(args)
    if "pullRequest(" in q:
        emit({"data": {"repository": {"pullRequest": None}}})
    if "user(login" in q:
        emit({"data": {"user": {"id": "U_bot", "createdAt": "2020-01-01T00:00:00Z"}}})
    # One Discussion, #1, in the plans repository: the one the pull requests close.
    discussion = None
    if "discussion(number:" in q:
        discussion = {"id": "D_1", "number": 1, "title": "Change the app", "body": "Change it.",
                      "author": {"__typename": "User", "login": "example-bot", "id": "U_bot"},
                      "lastEditedAt": None, "editor": None, "userContentEdits": {"totalCount": 0},
                      "labels": {"nodes": []}, "url": "https://example.invalid/d/1", "closed": False,
                      "comments": {"totalCount": 0, "pageInfo": {"hasNextPage": False}, "nodes": []}}
    emit({"data": {"repository": {
        "id": "R_1", "hasDiscussionsEnabled": True, "discussion": discussion,
        "discussionCategories": {"nodes": [{"id": "C_1", "name": "Ideas"}, {"id": "C_2", "name": "General"}]},
        "discussions": {"totalCount": 0, "pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}}}})
unhandled()
