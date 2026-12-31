#!/usr/bin/env bash
# scripts/lib/repo-resolve.sh — resolve project repo slug for portability.
#
# Usage (source this file, then call the function):
#   source "$(dirname "${BASH_SOURCE[0]}")/repo-resolve.sh"
#   REPO="$(_resolve_repo)"
#
# Resolution order. Steps 1 and 2 are those of ts-backend/src/config/repo.ts and
# the TUI, which read the project's files and nothing else; step 3 is still
# accepted here and in no TypeScript reader:
#   1. .autonomous-team/config.json "repo" field (of the PROJECT root: the
#      engine's grandparent on a layout 2 install, see _repo_project_root)
#   2. .autonomous-team/project.json "repo" field (same root)
#   3. AUTONOMOUS_TEAM_REPO environment variable
#   4. Fail loudly (prints an error to stderr, returns 1, no stdout).
#
# There is deliberately no hard-coded slug fallback in step 3: .autonomous-team/
# never ships in the open-source export, so a forked adopter with neither
# config.json nor the env var set would otherwise silently inherit this
# project's own repo slug (D#1870). This repo's config.json is committed
# with the real slug, so step 1 always resolves here and step 3 is never
# reached in our own runtime.

# Whatever loads this goes on to talk to the repositories: no password window
# when no person is there (scripts/lib/no-prompt.sh).
_REPO_NO_PROMPT="$(dirname "${BASH_SOURCE[0]}")/no-prompt.sh"
[[ ! -f "$_REPO_NO_PROMPT" ]] || source "$_REPO_NO_PROMPT"
unset _REPO_NO_PROMPT

# Treat a whitespace-only value the same as an unset one at every precedence
# step below (D#2536). A bare `[[ -n ]]` test lets "   " win a step and get
# echoed as a resolved slug — `_require_code_repo`'s own `-z` guard is built
# to stop exactly that from reaching `gh`, so a source this permissive
# defeats it before it ever runs. Parameter expansion only, no subshell: these
# resolvers are called per-command by design (CLAUDE.md: "resolve in the same
# statement that uses it"), so a fork per call here is a real, paid-every-time
# cost. Prints the trimmed value; callers that need the original untrimmed
# value keep using "$r" — this is a presence test, not a normalizer.
_repo_trim() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

# _repo_project_root -- the directory whose .autonomous-team/ holds this
# project's config.json and project.json. Derived from this file's own
# location, never the cwd (same rule as fx_engine/_repo.py):
#   layout 1  the engine tree is the project: <ROOT>/scripts/lib -> <ROOT>.
#   layout 2  the engine lives in <project>/.fulcrumaxe/engine, so the project
#             is the engine dir's grandparent. The engine tree there has no
#             config.json or project.json of its own (live bug 117: the lookup
#             read <project>/.fulcrumaxe/engine/.autonomous-team/config.json,
#             which does not exist, and the slug never resolved).
_repo_project_root() {
  local engine
  engine="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  if [[ "$(basename "$engine")" == "engine" && "$(basename "$(dirname "$engine")")" == ".fulcrumaxe" ]]; then
    (cd "$engine/../.." && pwd)
  else
    printf '%s\n' "$engine"
  fi
}

# _repo_json_field FILE KEY -- a string field of a JSON file; prints nothing and
# returns 0 when the file, the key or the value is missing or unreadable.
_repo_json_field() {
  [[ -f "$1" ]] || return 0
  python3 -I -c 'import json,sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
except Exception:
    v = ""
print(v if isinstance(v, str) else "")' "$1" "$2" 2>/dev/null || true
}

_resolve_repo() {
  local root r
  root="$(_repo_project_root)"
  # 1. the project's own config.json, 2. its project.json (a cloud install keeps
  # the slug only there), 3. the environment.
  r="$(_repo_json_field "$root/.autonomous-team/config.json" repo)"
  if [[ -n "$(_repo_trim "$r")" ]]; then echo "$r"; return; fi
  r="$(_repo_json_field "$root/.autonomous-team/project.json" repo)"
  if [[ -n "$(_repo_trim "$r")" ]]; then echo "$r"; return; fi
  if [[ -n "$(_repo_trim "${AUTONOMOUS_TEAM_REPO:-}")" ]]; then
    echo "$AUTONOMOUS_TEAM_REPO"
    return
  fi
  echo "error: could not resolve repo slug — set AUTONOMOUS_TEAM_REPO or add a \"repo\" field to .autonomous-team/config.json or .autonomous-team/project.json" >&2
  return 1
}

# _repo_project_allows SLUG -- 1 when this project's project.json names another
# repo, or cannot be read. 0 when it names SLUG (any case), names none, or is
# not there.
_repo_project_allows() {
  local file
  file="$(_repo_project_root)/.autonomous-team/project.json"
  [[ -e "$file" ]] || return 0
  python3 -I -c 'import json,sys
named = json.load(open(sys.argv[1])).get("repo")
named = "" if named is None else named
sys.exit(0 if isinstance(named, str) and named.strip().lower() in ("", sys.argv[2].strip().lower()) else 1)' "$file" "$1" 2>/dev/null
}

# --- Two names, one value ----------------------------------------------------
#
# Code, PRs and CI are moving to a public repo while Discussions stay in the
# private one. These accessors give that split a vocabulary *before* any call
# site uses it, so the consumers of _resolve_repo can be reclassified one
# subsystem at a time instead of in a flag day.
#
# Two optional config.json keys drive them:
#
#   "code_repo"        the repo that holds commits, PRs and CI.
#   "discussion_repo"  the repo that holds Discussions and Issues.
#
# Neither key is set in this tree, and neither is set by this change. With both
# absent every accessor returns exactly what _resolve_repo returns today, which
# is what makes adding them a no-op. Setting "code_repo" *is* the cutover, and
# belongs to the change that performs it.
#
# Precedence: the new keys are checked BEFORE AUTONOMOUS_TEAM_REPO, matching
# _resolve_repo's own documented order above (config.json first, env second).
# fx_engine/_repo.py documents the reverse — env is "highest priority" there — so
# its accessors check the env var first instead. That asymmetry is deliberate:
# each accessor obeys the resolver it lives in, because silently changing which
# lever an operator can trust is worse than the inconsistency. See
# fx_engine/_repo_planes.py's module docstring for the full reasoning.
#
# The asymmetry between the two accessors is deliberate:
#
#   _resolve_code_repo        falls back to _resolve_repo, fail-loudly step
#                             included. Every checkout has a code repo, so
#                             failing to resolve one is a real error.
#
#   _resolve_discussion_repo  prints nothing and returns 0 when nothing
#                             resolves. A forked adopter has no private twin,
#                             so "no Discussion plane" is a legitimate state and
#                             callers must branch on the empty string rather
#                             than treat it as a failure. It must not fall back
#                             to a hard-coded slug either: that would point a
#                             fork's Discussion reads at *our* repo, which is
#                             the hazard D#1870 exists to prevent.

# Read one string field from .autonomous-team/config.json. Prints nothing and
# returns 0 when the file, the key, or the value is missing — absent is the
# normal case here, so it is never an error.
_repo_config_field() {
  _repo_json_field "$(_repo_project_root)/.autonomous-team/config.json" "$1"
}

# The repo that holds commits, PRs and CI. Identical to _resolve_repo unless
# "code_repo" is set.
_resolve_code_repo() {
  local r
  r="$(_repo_config_field code_repo)"
  if [[ -n "$(_repo_trim "$r")" ]]; then echo "$r"; return; fi
  _resolve_repo
}

# The repo that holds Discussions and Issues. Identical to _resolve_repo unless
# "discussion_repo" is set — except that an unresolvable Discussion plane is
# empty-and-fine rather than an error. See the block comment above.
_resolve_discussion_repo() {
  local r
  r="$(_repo_config_field discussion_repo)"
  if [[ -n "$(_repo_trim "$r")" ]]; then echo "$r"; return; fi
  _resolve_repo 2>/dev/null || return 0
}

# _require_code_repo [context] — the code-plane slug, or abort without printing
# one. Prints the slug on stdout and returns 0; on failure prints an actionable
# error to stderr, prints NOTHING on stdout, and returns 1.
#
# Why every code-plane call site needs this rather than bare _resolve_code_repo:
#
#   `gh --repo ""` is not an error. gh exits 0 after silently resolving the slug
#   from the checkout's git remote, so an empty value does not fail — it
#   succeeds against whatever repo the caller happens to be standing in. The
#   REST spelling degrades the same way: `repos//pulls/1` is a 404 rather than a
#   refusal. An unresolved plane must therefore stop the caller *before* `gh`
#   runs, which is what the `|| exit 1` at each call site does with this.
#
# Usage at a call site that may exit:
#     REPO="$(_require_code_repo "auto-plan")" || exit 1
# Usage inside a sourced library (a top-level `exit` would kill the caller —
# resolve at source time, then check in each entry point):
#     _FOO_REPO="$(_resolve_code_repo 2>/dev/null || true)"
#     foo() { [[ -n "$_FOO_REPO" ]] || { echo "..." >&2; return 1; }; ... }
_require_code_repo() {
  local context="${1:-code-plane call}" r
  r="$(_resolve_code_repo 2>/dev/null || true)"
  if [[ -z "$(_repo_trim "$r")" ]]; then
    echo "error: ${context}: could not resolve the code repo — refusing to run against an unresolved plane, because \`gh --repo \"\"\` silently falls back to the checkout's git remote instead of failing. Add a \"code_repo\" (or \"repo\") field to .autonomous-team/config.json, or set AUTONOMOUS_TEAM_REPO." >&2
    return 1
  fi
  printf '%s\n' "$r"
}

# _resolve_code_plane_remote [dir] — the git remote NAME whose URL points at
# the code plane, or abort without printing one (D#1940 FM-5).
#
# Every tree-provisioning path used to fetch PR refs/branches from the git
# remote literally named "origin", which is the Discussion plane. PR numbers
# collide across the two planes, and that fetch SUCCEEDS — silently landing
# the wrong plane's commit under a matching PR number. `code_repo` resolves a
# *slug* ("fulcrumaxe/fulcrumaxe"); git fetch needs a *remote name*. This
# bridges the two by matching each configured remote's URL against the
# resolved slug, rather than hardcoding the remote name "code-plane" — this
# checkout's convention is not a guarantee for every checkout.
#
# Prints the remote name on stdout and returns 0; on failure prints nothing
# on stdout, an actionable message on stderr, and returns 1 — never guesses
# "origin" as a fallback, because a wrong-plane fetch that succeeds silently
# is exactly the defect this exists to close.
#
# [dir] defaults to the current directory; pass the parent/worktree repo path
# when resolving for a tree other than the one this file lives in.
#
# CODE_PLANE_REMOTE_OVERRIDE — test-only escape hatch, mirrors the
# WTC_*_OVERRIDE convention in scripts/lib/worktree-claims.sh: when set, its
# value is returned as-is with no remote lookup and no _require_code_repo
# call, so fixtures can exercise the fetch logic against synthetic local
# repos without a real "fulcrumaxe/fulcrumaxe" GitHub remote configured.
#
# Deliberately gated on `-n` alone, not also on PYTEST_CURRENT_TEST: the only
# consumers of this override are the bash suites in tests/ (invoked directly
# via `bash tests/...sh`, never through pytest), so PYTEST_CURRENT_TEST is
# never set in the context that legitimately needs this override. Adding
# that check would not add safety in production (the var is already unset
# there either way) and would break the bash fixtures that are this
# override's actual reason to exist. Matches the WTC_* convention exactly
# for the same reason WTC_* uses it: the -n check plus this being a var no
# operator has reason to export is the whole guard.
_resolve_code_plane_remote() {
  local dir="${1:-.}" repo remote

  if [[ -n "${CODE_PLANE_REMOTE_OVERRIDE:-}" ]]; then
    printf '%s\n' "$CODE_PLANE_REMOTE_OVERRIDE"
    return 0
  fi

  repo="$(_require_code_repo "_resolve_code_plane_remote")" || return 1

  # Match on URL, not name: "https://github.com/OWNER/NAME(.git)?" or the
  # scp-like "git@github.com:OWNER/NAME(.git)?" form both end in "[:/]OWNER/NAME"
  # optionally followed by ".git". Anchored at $ so e.g. "fulcrumaxe/fulcrumaxe"
  # does not also match a sibling repo like "fulcrumaxe/fulcrumaxe-internal".
  remote="$(git -C "$dir" remote -v 2>/dev/null | awk -v repo="$repo" '
    { url = $2 }
    url ~ ("[:/]" repo "(\\.git)?$") { print $1; exit }
  ')"
  if [[ -z "$remote" ]]; then
    echo "error: _resolve_code_plane_remote: no git remote in '$dir' has a URL matching the code plane '$repo' (checked: $(git -C "$dir" remote 2>/dev/null | tr '\n' ' '))" >&2
    return 1
  fi
  printf '%s\n' "$remote"
}
