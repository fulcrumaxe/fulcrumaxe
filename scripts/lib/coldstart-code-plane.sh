#!/usr/bin/env bash
# scripts/lib/coldstart-code-plane.sh — `coldstart.sh --code-repo --code-default-branch`.
#
# Two-repo mode: the Discussions, the team log and the overlay stay in the
# repo the engine is installed in, while product code, PRs and CI live in a
# second (code) repo. This module writes the keys that switch the engine onto
# that plane layout, into BOTH .autonomous-team/config.json (read by bash and
# TypeScript) and .autonomous-team/project.json (read by Python). Writing only
# one leaves two thirds of the engine on the old layout without an error.
#
#   repo                  unchanged (the repo the engine is installed in)
#   discussion_repo       = repo
#   code_repo             = --code-repo
#   code_default_branch   = --code-default-branch
#   pr_plane_default      = "code"
#   code_branch_prefix    = "fx/"  (every branch the engine creates on the
#                           code plane starts with it; scripts/lib/code-plane-pr.sh
#                           enforces it only when this key is set)
#   code_copy             = true   (the engine keeps the installed repo's copy
#                           of the code up to date, scripts/lib/code_copy.py;
#                           without this key it never writes there)
#
# Idempotent: when every key already holds the wanted value the files are not
# touched at all, so a re-run is byte-identical. A first write keeps the
# existing key order and appends the new keys, and never rewrites other keys.
#
# Sourced by scripts/coldstart.sh. Functions:
#   coldstart_code_plane_validate REPO BRANCH  -> 0 valid, 1 (message on stderr)
#   coldstart_code_plane_precheck PLANS_REPO CODE_REPO BRANCH
#       -> 0 two different repos this gh account can push to, 1 otherwise
#   coldstart_code_plane_apply REPO_PATH REPO BRANCH [STATE_DIR]
#       -> 0 written or already current, 1 refused/failed (message on stderr)
#   STATE_DIR's project.json, when there is one, gets the same keys.

coldstart_code_plane_precheck() {
  local plans="$1" code="$2" branch="$3" r
  local LC_ALL=C  # ASCII ranges, whatever the person's locale
  coldstart_code_plane_validate "$code" "$branch" || return 1
  if [[ ! "$plans" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: the plans repo must be OWNER/NAME, got: ${plans:-<empty>}" >&2
    return 1
  fi
  if [[ "${plans,,}" == "${code,,}" ]]; then
    echo "ERROR: --code-repo must differ from the plans repo ($plans). Nothing was created on GitHub." >&2
    return 1
  fi
  for r in "$plans" "$code"; do
    if [[ "$(gh api "repos/$r" --jq .permissions.push 2>/dev/null)" != "true" ]]; then
      echo "ERROR: the active gh account cannot push to $r (missing, or no access). Nothing was created on GitHub." >&2
      return 1
    fi
  done
}

coldstart_code_plane_validate() {
  local repo="$1" branch="$2" owner name
  local LC_ALL=C
  if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "ERROR: --code-repo must be OWNER/NAME (letters, digits, . _ -), got: ${repo:-<empty>}" >&2
    return 1
  fi
  owner="${repo%%/*}"; name="${repo#*/}"
  if [[ "$owner" == "." || "$owner" == ".." || "$name" == "." || "$name" == ".." ]]; then
    echo "ERROR: --code-repo must be OWNER/NAME, got: $repo" >&2
    return 1
  fi
  if [[ -z "$branch" ]]; then
    echo "ERROR: --code-default-branch must not be empty" >&2
    return 1
  fi
  if [[ "$branch" == refs/* || "$branch" == /* || "$branch" == -* || "$branch" == "HEAD" ]]; then
    echo "ERROR: --code-default-branch must be a plain branch name, not a ref or option: $branch" >&2
    return 1
  fi
  if [[ ! "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
    echo "ERROR: --code-default-branch is not a valid branch name: $branch" >&2
    return 1
  fi
  return 0
}

# The engine reads and pushes code through the remote named code-plane.
# check: 0 when there is none yet or it already points at CODE_REPO.
coldstart_code_plane_remote_check() {
  local repo_path="$1" code="${2,,}" url seen=""
  git -C "$repo_path" config --get remote.code-plane.url >/dev/null 2>&1 || return 0
  for url in "$(git -C "$repo_path" config --get remote.code-plane.url)" \
             "$(git -C "$repo_path" config --get remote.code-plane.pushurl)"; do
    [[ -n "$url" ]] || continue
    seen="${url,,}"; seen="${seen%/}"; seen="${seen%.git}"
    if [[ "$seen" != *github.com[:/]"$code" ]]; then
      # An address can carry a token: never print what stands before the @.
      [[ ! "$url" =~ ^([A-Za-z][A-Za-z0-9+.-]*://).*@(.*)$ ]] || url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
      echo "ERROR: the git remote code-plane already points at $url, not at $2. Nothing was changed; rename or remove that remote and run again." >&2
      return 1
    fi
  done
}

# add: creates the remote (ssh when origin uses ssh) unless it exists, then fetches it.
coldstart_code_plane_remote_add() {
  local repo_path="$1" code="$2" url
  coldstart_code_plane_remote_check "$repo_path" "$code" || return 1
  if ! git -C "$repo_path" config --get remote.code-plane.url >/dev/null 2>&1; then
    url="https://github.com/$code.git"
    case "$(git -C "$repo_path" config --get remote.origin.url)" in
      git@*|ssh://*) url="git@github.com:$code.git" ;;
    esac
    git -C "$repo_path" remote add code-plane "$url" || return 1
  fi
  if ! git -C "$repo_path" fetch --quiet code-plane; then
    echo "ERROR: could not fetch the git remote code-plane ($code). Fix the access and run again." >&2
    return 1
  fi
}

coldstart_code_plane_apply() {
  local repo_path="$1" code_repo="$2" code_branch="$3" state_dir="${4:-}"
  python3 -I - "$repo_path/.autonomous-team" "$code_repo" "$code_branch" "$state_dir" <<'PYEOF'
import json, os, stat, sys, tempfile

team_dir, code_repo, branch, state_dir = sys.argv[1:5]
paths = [os.path.join(team_dir, "config.json"), os.path.join(team_dir, "project.json")]
state_copy = os.path.join(state_dir, "project.json") if state_dir else ""
if state_copy and os.path.lexists(state_copy):
    paths.append(state_copy)


def refuse_symlinks(path):
    """Never read or write through a symlink: the target, the temp name the
    old writer used (<path>.tmp) and the parent directory must all be real."""
    for p in (os.path.dirname(path), path, path + ".tmp"):
        if os.path.islink(p):
            sys.exit(f"ERROR: refusing to touch {path}: {p} is a symlink")


def load(path):
    refuse_symlinks(path)
    if not os.path.exists(path):
        return {}
    try:
        doc = json.load(open(path))
    except Exception as exc:
        sys.exit(f"ERROR: {path} is not valid JSON: {exc}")
    if not isinstance(doc, dict):
        sys.exit(f"ERROR: {path} is not a JSON object")
    return doc


docs = {p: load(p) for p in paths}
# The repo the engine is installed in: the one both files already agree on.
repos = {str(d.get("repo") or "").strip() for d in docs.values()} - {""}
if len(repos) != 1:
    sys.exit(
        "ERROR: cannot tell which repo holds the Discussions: config.json, project.json and the "
        f"state folder's copy must carry one agreed \"repo\" first (found: {sorted(repos) or 'none'})"
    )
repo = repos.pop()
if repo.lower() == code_repo.lower():
    sys.exit(f"ERROR: --code-repo must differ from the repo the engine is installed in ({repo})")

want = {
    "repo": repo,
    "discussion_repo": repo,
    "code_repo": code_repo,
    "code_default_branch": branch,
    "pr_plane_default": "code",
    "code_branch_prefix": "fx/",
    "code_copy": True,
}
os.makedirs(team_dir, exist_ok=True)
for path in docs:
    refuse_symlinks(path)


def write_atomic(path, doc):
    """Temp file made by mkstemp in the same directory (O_EXCL, never follows a
    planted name), mode kept, fsynced, then renamed over the real file."""
    refuse_symlinks(path)
    mode = stat.S_IMODE(os.lstat(path).st_mode) if os.path.lexists(path) else 0o644
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=os.path.basename(path) + ".", suffix=".new")
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump(doc, fh, indent=2)
            fh.write("\n")
            fh.flush()
            os.fchmod(fh.fileno(), mode)
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        if os.path.lexists(tmp):
            os.unlink(tmp)
        raise


changed = []
for path, doc in docs.items():
    if all(doc.get(k) == v for k, v in want.items()):
        continue
    doc.update(want)
    write_atomic(path, doc)
    changed.append(os.path.basename(path))
print(f"[coldstart] code plane {code_repo} (default branch {branch}): "
      + ("wrote " + ", ".join(changed) if changed else "already configured"))
PYEOF
}
