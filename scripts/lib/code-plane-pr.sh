#!/usr/bin/env bash
# scripts/lib/code-plane-pr.sh — build a code-plane commit without touching
# any local ref, branch, index, or working tree.
#
# An agent worktree's history is unrelated to the code plane's history (their
# merge-base is empty), so the worktree's own auto-created branch can never
# serve as a PR head there, and the obvious repair — checkout/switch/branch/
# reset/clean/worktree/restore — is refused by the sandbox regardless of cwd.
# This helper builds the commit entirely out of git plumbing (read-tree,
# ls-tree, hash-object, write-tree, commit-tree), none of which touches a
# local ref, the real index, or the working tree, so none of it is refused.
#
# Usage (source, then call the dispatcher):
#   source scripts/lib/code-plane-pr.sh
#   REF=$(code_plane_pr default-ref)                      # code-plane/<code_default_branch>
#   DIR=$(code_plane_pr extract --ref "$REF")            # resolved sha printed on stderr
#   SHA=$(code_plane_pr build --target-ref "$REF" --base-ref <sha extract printed> \
#           --branch my-fix --message "fix the thing" \
#           path/to/file.txt=/private/scratch/file.txt)
#
# Or invoke directly:
#   bash scripts/lib/code-plane-pr.sh build --target-ref <ref> --base-ref <ref> \
#     --branch <name> --message <msg> [--skip-guards <reason>] \
#     [--mode <repo-path>=<100644|100755>] \
#     <repo-path>=<local-file> [...]
#   bash scripts/lib/code-plane-pr.sh extract --ref <ref>
#   bash scripts/lib/code-plane-pr.sh push --remote <name> --branch <name> \
#     --commit <sha> [--skip-guards <reason>]
#   bash scripts/lib/code-plane-pr.sh scan <sha> <base-sha>   (plane-scan.sh;
#     `push` runs the same checks itself in a project that mirrors)
#
# Three disciplines this file enforces so an agent never has to remember them:
#
#   1. Byte-identity by hash, not by eye. `build` takes a --target-ref (the
#      commit the new commit is parented on) and a required --base-ref (what
#      the caller believed the current state was when it started editing —
#      pass the sha `extract` printed on stderr, or --target-ref's own value
#      again for the genuine no-gap case). Omitting --base-ref is a usage
#      error (exit 2): a plane-sensitive input that can be silently defaulted
#      is exactly the defect this discipline exists to prevent — a caller who
#      forgets the flag must be refused, not silently blended. For every
#      touched path that exists on --target-ref, the blob recorded there is
#      compared by hash against the blob recorded at the same path on
#      --base-ref. If they differ, the path moved on the target between the
#      caller's base and now, and `build` refuses (exit 3) rather than
#      silently discarding whichever side lost. The same for a path the target
#      added since --base-ref (refused unless the content is the same) and one
#      it deleted since. A path on neither is a new file, not a divergence.
#
#   2. The file mode is read, never guessed. `build` reads the mode for an
#      existing path from `git ls-tree` on --target-ref. A brand-new path (not
#      present on --target-ref) has no target mode to read; rather than
#      defaulting blind, it reads the one real signal available — the local
#      source file's own executable bit — and writes 100755 or 100644
#      accordingly. A derived file this step regenerates itself (a mirror or
#      the manifest) is never executable, so it falls back to the target's
#      recorded mode, or 100644 if the path is brand new.
#
#      An explicit `--mode <repo-path>=<100644|100755>` overrides both of the
#      above for that one path — the only way to ship an intended mode flip
#      on a path whose content is unchanged. It is never inferred from the
#      local file's executable bit (a worktree checkout can carry a wrong
#      one); the caller must ask for it by value. `--mode` may be repeated
#      for different paths. A usage error (exit 2): a value other than the
#      literal `100644` or `100755`; the same path given twice with
#      conflicting values; or a path that is not one of the PATH=LOCALFILE
#      pairs being written.
#
#   3. The scratch/index path is private and per-invocation. Every call uses
#      its own `mktemp -d` — never a fixed location — so two concurrent
#      invocations never share state, and a run that gets its scratch
#      directory wiped out from under it (a deleted session scratchpad, a
#      killed sibling process) never corrupts a different invocation's tree.
#
# `build` also self-verifies its own scope before returning a commit sha:
# it diffs the built commit against its parent and refuses (exit 4) unless
# the changed-path set is exactly the set of paths it was asked to write,
# UNION any path this step itself regenerated (see below).
#
# Derived files (D#2578)
# -----------------------
# Every code-plane commit goes through this helper, so this is the one place
# that can regenerate the derived files it can regenerate safely — before the
# commit exists, in a tree CI would actually see — instead of a human
# remembering to run a command after the fact and finding out from a red CI
# check. After the requested paths are staged (tree T1), and before
# commit-tree, `build`:
#
#   1. Extracts T1 into a private, per-invocation scratch tree (never the
#      caller's worktree — `detect_wrong_plane()` in manifest.py would refuse
#      there anyway, since it never has a populated archive/).
#   2. Regenerates the `agents/` and `commands/` mirrors for any written
#      `.claude/agents/*.md` / `.claude/commands/*.md` path, skipping any
#      pair listed in scripts/ci/twin-divergence-allowlist.json.
#   3. Regenerates engine/manifest.json by running
#      scripts/engine-sync/manifest.py generate (by absolute path) against
#      that same scratch tree. The regeneration is refused (exit 5) if it
#      would change a manifest entry for a path outside the union of what
#      the caller wrote and what this step itself regenerated — the "bounded
#      regeneration" guarantee: a full regenerate's diff is otherwise
#      unreviewably large, which is why this only ever widens the diff to
#      cover paths that are already part of this change.
#   4. Runs the three CI guards that check derived files
#      (scripts/ci/engine-manifest-guard.py, scripts/ci/ruff-ratchet.py,
#      scripts/ci/commands-twin-divergence-guard.sh) against the regenerated
#      scratch tree, and refuses (exit 5) if any of them would redden CI —
#      except `ruff-ratchet.py` exiting something other than 0 or 1 (for
#      example, no `ruff` on PATH), which is a loud WARN, not a refusal: a
#      guard that blocks real work over an environment gap gets disabled.
#      `engine-manifest-guard.py` and `commands-twin-divergence-guard.sh`
#      each refuse on ANY non-zero exit. A guard script absent from the
#      materialized tree (an old --target-ref, or a fixture that doesn't
#      carry it) is a stderr NOTE and is skipped — CI cannot run a guard the
#      tree doesn't have either.
#   5. Runs the full behavioural guard suite, scripts/ci/run-guards.sh,
#      against that same scratch tree (D#2622) — the tree `build` is about
#      to commit, not the caller's own checkout and not code-plane main.
#      `git archive | tar -x` alone leaves no `.git`, which is fine for
#      steps 1-4 but not for a guard that reads `git ls-files` to find its
#      subject set, so this step first turns the scratch tree into a
#      minimal, disposable git repo: `git init`, an
#      objects/info/alternates file pointing at this process's own object
#      store (read-only — nothing is ever written back through it), then
#      `git read-tree` of the exact tree already on disk. None of that is
#      one of the seven verbs (checkout/switch/branch/reset/clean/worktree/
#      restore) this script is never allowed to touch. AUTONOMOUS_TEAM_REPO
#      and AUTONOMOUS_TEAM_STATE_DIR are set explicitly for that one
#      subprocess call. AUTONOMOUS_TEAM_REPO comes from the caller's
#      `--code-repo <owner/name>` argument to `build` — never resolved from
#      the tree, because the code plane ships no
#      .autonomous-team/config.json for a tree-local resolution to read, and
#      never inherited from this shell's own AUTONOMOUS_TEAM_REPO either, so
#      an unrelated value already exported by the caller's shell can't reach
#      the guards by accident (D#2622 fix round 1 — the first cut tried to
#      resolve from the tree's own config, which can never exist, and so
#      silently fell through to whatever the caller's shell happened to have
#      set). `build` refuses (exit 2) if the runner is present in the tree
#      but `--code-repo` was not given. AUTONOMOUS_TEAM_STATE_DIR always
#      points at a scratch dir under the build's own scratch. The run is
#      bounded (`timeout 300`); a timeout is a refusal, not a pass. Refuses
#      (exit 5) naming the failing guard(s) on any non-zero exit.
#      scripts/ci/run-guards.sh absent from the materialized tree (an old
#      --target-ref, or a fixture that doesn't carry it) is a stderr NOTE
#      and is skipped, same discipline as step 4.
#   6. Never regenerates scripts/ruff-known-findings.txt. Lowering it is a
#      judgement call ("this finding is fixed, not moved"), not a mechanical
#      derivation — see ruff-ratchet.py's own header. A finding that stops
#      reproducing refuses (exit 5) and names the exact baseline line to
#      change.
#
# `--skip-guards "<reason>"` on `build` or `push` skips steps 1-5 above (a
# loud WARN on stderr quoting the reason) and, on `push`, skips the
# re-verification before the network call. This exists so a guard red on
# main itself can never block the PR that fixes it. An empty or missing
# reason is a usage error (exit 2).
#
# Exit codes from `build`:
#   0  success — commit sha printed on stdout
#   2  usage error (bad args, unresolvable ref, missing local file, a
#      derived-files step that could not even run — for example
#      manifest.py itself failing)
#   3  byte-identity divergence between --base-ref and --target-ref
#   4  scope check failed — built commit touches more/fewer paths than asked
#      (asked = the requested paths union whatever this step regenerated)
#   5  a derived-file guard refused the commit (bounded-regeneration
#      overflow, a failing CI guard, or a ruff-baseline over-allowance), or
#      the full run-guards.sh suite failed (or timed out) against the tree
#      about to be committed; stderr names the offending path or guard(s).
#      --skip-guards bypasses this.
#
# Exit codes from `push`:
#   0  pushed (or, with --skip-guards, attempted the push regardless of
#      guard state — a real transport failure still exits non-zero)
#   2  usage error
#   5  the commit being pushed fails a derived-file guard; refused before
#      any network call ("push: REFUSED" on stderr). --skip-guards bypasses
#      this and proceeds straight to the transport.
#
# This file never runs `gh`, never pushes except via the `push` command
# above, and never resolves a repo slug — that stays in the caller's hands
# (see scripts/lib/repo-resolve.sh and `_resolve_code_repo`), matching the
# repo-scope card's boundary between "build the commit" and "open the PR".
# `--code-repo` on `build` (D#2622, step 5 above) does not change this: it is
# a plain string the caller already resolved for its own purposes (the same
# slug it uses to open the PR), handed to this file only so the one
# `run-guards.sh` subprocess can see it as AUTONOMOUS_TEAM_REPO. This file
# still performs no resolution of its own, feeds nothing to `push`, and
# picks no remote from it.
#
# This file stays a single, self-contained script — executors copy it alone
# into a scratch directory — so it never `source`s a sibling file. It may
# still *run* scripts out of the materialized tree as subprocesses
# (`bash "$tree/scripts/lib/agents-plugin-mirror.sh" ...`,
# `python3 "$tree/scripts/engine-sync/manifest.py" generate`), which is not
# the same thing: those run in a private scratch tree that this process
# happens to have built, not as part of this file's own definition.

set -uo pipefail

# No password window when no person is there to answer it.
[[ ! -f "$(dirname "${BASH_SOURCE[0]}")/no-prompt.sh" ]] || source "$(dirname "${BASH_SOURCE[0]}")/no-prompt.sh"

code_plane_pr_usage() {
  cat <<'EOF'
scripts/lib/code-plane-pr.sh — build a code-plane commit without touching a
local ref, branch, index, or working tree.

  build   --target-ref <ref> --base-ref <ref> --branch <name>
          --message <msg> [--skip-guards <reason>] [--code-repo <owner/name>]
          [--overlay-file <path>]
          [--delete <repo-path>] [--merged <repo-path>] [--allow-revert <repo-path>]
          --delete removes a file (refused like a change if the target's
          version is not the base's). --merged: that file differs on the target
          and already holds the target's change (a clean three-way merge).
          In a project that mirrors, build also requires --target-ref to be the
          freshly fetched default branch of the code repository, refuses a
          rebuild of an existing branch that drops lines the base gained
          (exit 8; --allow-revert <path> accepts it for that file) and runs the
          same checks as push on the commit before printing it. The fresh-tip
          and stale-rebuild checks belong to build; push does not repeat them.
          --stack-on <public-branch> (mirroring only; also on push): the branch
          must be the head of an open pull request of the code repository, and
          --target-ref its fetched tip; the commit is built on that tip.
          --rebasing (open --rebase-onto-main passes it): the published commit's
          parent is the old base, a stack parent that has since been merged.
          A path cannot be both listed and deleted.
          When config has code_branch_prefix (two-repo mode writes "fx/"), --branch
          must start with it and anything else is refused (exit 5); unset = unchecked,
          except that an fx/ branch is refused (exit 5) unless the prefix is "fx/":
          fx/ is reserved for the cloud's install and merged by the owner by hand.
          A PATH on the overlay list (.autonomous-team/plane-overlay.txt of the
          caller's checkout, and of --overlay-file when one is named; a named
          file that is missing refuses) is refused (exit 5).
          [--mode <repo-path>=<100644|100755>] ...
          <repo-path>=<local-file> [<repo-path>=<local-file> ...]
          --base-ref is required (pass the sha `extract` printed on stderr,
          or --target-ref's own value again for the genuine no-gap case).
          --mode <repo-path>=<100644|100755> sets the mode for that one path
          explicitly, whether it already exists on --target-ref or is new —
          the only way to flip an existing path's mode when its content is
          unchanged. It is never inferred from the local file's executable
          bit. Repeatable, one path per flag. A value other than
          100644/100755, the same path given twice with conflicting values,
          or a path that is not one of the PATH=LOCALFILE pairs below is a
          usage error (exit 2).
          Regenerates engine/manifest.json and the agents//commands/
          mirrors from the tree it just built, then runs the full
          scripts/ci/run-guards.sh suite against that same tree, and
          refuses (exit 5) if the result would still redden CI for a
          derived-file reason or if any behavioural guard fails.
          --code-repo <owner/name> is the repo slug the CALLER already
          resolved (the same slug it uses to open the PR — see
          scripts/lib/repo-resolve.sh's _resolve_code_repo, run from the
          caller's own checkout). It is required whenever
          scripts/ci/run-guards.sh exists in the tree being built: the code
          plane ships no .autonomous-team/config.json, so a tree-local
          resolution can never succeed, and this file never falls back to
          its own shell's AUTONOMOUS_TEAM_REPO — omitting --code-repo in
          that case is a refusal (exit 2), not a silent pass.
          --skip-guards "<reason>" skips that regeneration and both guard
          checks entirely (loud WARN on stderr) — an empty/missing reason
          is a usage error (exit 2).
          Prints the built commit sha on stdout on success.

  open    --branch <name> --title <title> --body-file <file>
          (--base-ref <sha> | --no-base-gap) [--message <msg>] [--label <name>]...
          [--force [--expect <sha>]] [--stack-on <branch> | --rebase-onto-main]
          [--delete/--merged/--allow-revert <repo-path>]... [--skip-guards <reason>]
          <repo-path>[=<local-file>] ...
          For a project that mirrors: scans the title, message and body, then
          build, push and `gh pr create` on the code repository (or, when the
          pull request is open already, prints its number). --rebase-onto-main
          --force --base-ref <old parent tip> rebuilds a stacked branch on the
          default branch after its parent merged and sets the PR's base to it.

  default-ref
          Prints code-plane/<code_default_branch> from .autonomous-team/config.json
          (code-plane/main when unset). Use it wherever a ref is needed instead
          of writing code-plane/main.

  extract --ref <ref>
          Extracts <ref>'s tree into a fresh, private scratch directory
          (mktemp -d) and prints that directory's path.

  push    --remote <name> --branch <name> --commit <sha>
          [--skip-guards <reason>] [--force [--expect <sha>]]
          --force overwrites only the commit this worktree last pushed to
          <branch>, or the one --expect names.
          Re-verifies <sha>'s tree against the three derived-file guards
          before pushing, and refuses (exit 5, "push: REFUSED") if one
          fails — before any network call. --skip-guards "<reason>" skips
          the re-verification (loud WARN) and proceeds to the transport.
          Pushes <sha> to refs/heads/<branch> on <remote>; <branch> must carry
          code_branch_prefix when config sets it (else exit 5).
          Always checked, --skip-guards or not: every address of <remote> is
          code_repo, and <sha> has one parent, on the freshly fetched default
          branch of the code repository, and is one commit ahead of it
          (refused: exit 1; fetch failed: exit 7). Network call.
          Also always: <branch> is a plain name and not the default branch, and
          no path the commit touches is on the overlay list (refused: exit 5).
          Tags never travel along; replace refs and grafts are ignored.

See the header comment in this file for the disciplines `build` enforces.
EOF
}

# ── internal helpers ─────────────────────────────────────────────────────────

# Config lookups, from the caller's checkout (.autonomous-team/config.json;
# AUTONOMOUS_TEAM_CONFIG overrides the path). Self-contained on purpose: this
# file must not source a sibling. Prints the string value of KEY, or nothing.
_cpp_config_get() {
  local key="$1" cfg="${AUTONOMOUS_TEAM_CONFIG:-}" top
  if [[ -z "$cfg" ]]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    [[ -n "$top" ]] && cfg="$top/.autonomous-team/config.json"
  fi
  [[ -n "$cfg" && -f "$cfg" ]] || return 0
  python3 -I -c '
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
except Exception:
    v = ""
print(v if isinstance(v, str) else "")
' "$cfg" "$key" 2>/dev/null || true
}

# code-plane/<code_default_branch>; code-plane/main when the key is unset.
_cpp_default_ref() {
  local branch
  branch="$(_cpp_config_get code_default_branch)"
  printf 'code-plane/%s\n' "${branch:-main}"
}

# Branch naming. Only when `code_branch_prefix` is set in config (two-repo
# mode: `coldstart.sh --code-repo` writes "fx/") must every branch this script
# builds or pushes on the code plane start with that prefix; anything else is
# refused (exit 5). The relay the engine pushes through accepts nothing else,
# and the prefix keeps the engine's branches apart from the person's own.
# With the key unset nothing is checked, as before. Never a ref, an option or
# a traversal.
_cpp_check_branch() {
  # _cpp_check_branch <verb> <branch>
  local verb="$1" branch="$2" prefix rest
  prefix="$(_cpp_config_get code_branch_prefix)"
  # `fx/` is reserved for the cloud's install (its install and update pull
  # requests, merged by the owner by hand). The engine may name its own branch
  # `fx/<name>` only when two-repo mode set code_branch_prefix to "fx/" (the
  # relay needs it, and the pull request is on the code plane, not the
  # Discussion plane merge-and-hook.sh guards). Anywhere else it is refused.
  if [[ "$branch" == fx/* && "$prefix" != "fx/" ]]; then
    _cpp_err "$verb: REFUSED — branch '$branch' starts with fx/, a prefix reserved for the cloud's install (the owner merges those pull requests by hand, and merge-and-hook.sh refuses them). Name your branch without it, for example 'engine/<name>' or just '<name>'"
    return 5
  fi
  if [[ -n "$prefix" ]]; then
    if [[ ! "$prefix" =~ ^[A-Za-z0-9._-]+/$ ]]; then
      _cpp_err "$verb: REFUSED — code_branch_prefix '$prefix' in config is not a single path segment ending in '/'"
      return 5
    fi
    rest="${branch#"$prefix"}"
    if [[ "$branch" != "$prefix"* ]] \
       || [[ ! "$rest" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] \
       || [[ "$branch" == *..* || "$branch" == *.lock || "$branch" == *. || "$branch" == */.* ]] \
       || [[ ${#branch} -gt 200 ]] \
       || ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
      _cpp_err "$verb: REFUSED — branch '$branch' is not a ${prefix}<name> branch; code_branch_prefix is set, so every code-plane branch the engine creates is ${prefix}<name> (letters, digits, . _ - and /)"
      return 5
    fi
  fi
  # With or without a prefix: nothing git could read as an option or a refspec.
  if [[ ! "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] \
     || ! git check-ref-format "refs/heads/$branch" >/dev/null 2>&1; then
    _cpp_err "$verb: REFUSED — '$branch' is not a plain branch name (letters, digits, . _ - and /, starting with a letter or digit)"
    return 5
  fi
  return 0
}

# Refuses (exit 5) any PATH being written that is on the overlay list: the
# private paths of the install (.autonomous-team/plane-overlay.txt, written by
# the cloud at install). File format (what the cloud's FINALIZE must write):
#   - UTF-8 text, one entry per line; blank lines and lines starting with `#`
#     are ignored; surrounding whitespace and leading/trailing `/` are dropped.
#   - An entry is a repo-relative path or a glob. `*` and `?` match within one
#     path segment, `**` matches across segments, everything else is literal.
#   - An entry also covers everything beneath it, as a directory: `docs/private`
#     and `docs/private/` and `docs/private/**` all cover `docs/private/a/b.md`.
#   - `**/` also matches zero directories (`**/*.pem` covers a root-level `a.pem`),
#     and a trailing `/**` also matches the directory itself (`**/secret/**` covers
#     `secret/k`; `src/**/gen` covers `src/gen`).
#   - Matching ignores case and Unicode normal form (NFC), and the path being
#     written is normalised first (`./x`, `a/../x`); an absolute, backslashed or `..`-escaping path is refused.
#   - Absent file = no overlay, nothing refused; present but unreadable = refused.
# build's --overlay-file names a further list; it does not replace the default one.
_cpp_check_overlay() {
  # _cpp_check_overlay <verb> <overlay-file-or-empty> <repo-path>...
  local verb="$1" overlay="$2"; shift 2
  [[ "$verb" == build || "$verb" == push ]] || { _cpp_err "overlay check: '$verb' is not build or push — refusing"; return 2; }
  if [[ -z "$overlay" ]]; then
    local top
    top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    [[ -n "$top" ]] && overlay="$top/.autonomous-team/plane-overlay.txt"
  fi
  [[ -n "$overlay" && -e "$overlay" ]] || return 0
  if [[ ! -f "$overlay" || ! -r "$overlay" ]]; then
    _cpp_err "$verb: REFUSED — overlay list '$overlay' exists but cannot be read"
    return 5
  fi
  local out rc=0
  out="$(python3 -I - "$overlay" "$@" <<'PYEOF'
import posixpath, re, sys, unicodedata

overlay, paths = sys.argv[1], sys.argv[2:]


def fold(x):
    return unicodedata.normalize("NFC", x).casefold()


MAX_DEEP = 4   # `**` groups per entry after collapsing; more can backtrack badly
MAX_STARS = 4  # single `*` per path segment; `*a*a*a*...` backtracks polynomially


def rx(pat):
    out, i, deep, stars, worst = [], 0, 0, 0, 0
    while i < len(pat):
        c = pat[i]
        if pat.startswith("/**", i) and i + 3 == len(pat):
            out.append("(?:/.*)?")      # `a/**` also matches `a` itself
            i += 3
            deep += 1
            continue
        if pat.startswith("**/", i):
            out.append("(?:.*/)?")      # `**/x` matches `x` at the root too
            i += 3
            while pat.startswith("**/", i):   # `**/**/` is the same set as `**/`
                i += 3
            deep += 1
            continue
        if pat.startswith("**", i):
            out.append(".*")
            i += 2
            deep += 1
            continue
        if c == "/":
            stars = 0
        elif c == "*":
            stars += 1
            worst = max(worst, stars)
        out.append("[^/]*" if c == "*" else "[^/]" if c == "?" else re.escape(c))
        i += 1
    return "".join(out), deep, worst


pats = []
toomany = []
toomanystar = []
for line in open(overlay, encoding="utf-8"):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    line = line.lstrip("/").rstrip("/")
    if line:
        body, deep, worst = rx(fold(line))
        if deep > MAX_DEEP:
            toomany.append(line)
            continue
        if worst > MAX_STARS:
            toomanystar.append(line)
            continue
        pats.append(re.compile(body + "(/.*)?", re.S))

for t in toomany:
    print(f"TOOMANY:{t}")
for t in toomanystar:
    print(f"TOOMANYSTAR:{t}")

bad = []
for raw in paths:
    norm = posixpath.normpath(raw) if raw else ""
    if not raw or raw.startswith("/") or "\\" in raw or norm.startswith("..") or norm == ".":
        print(f"BADPATH:{raw}")
        continue
    key = fold(norm)
    if any(p.fullmatch(key) for p in pats):
        bad.append(raw)
for b in bad:
    print(f"OVERLAY:{b}")
PYEOF
  )" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    _cpp_err "$verb: REFUSED — could not evaluate the overlay list '$overlay'"
    return 5
  fi
  local line hit=0
  while IFS= read -r line; do
    case "$line" in
      OVERLAY:*) _cpp_err "$verb: REFUSED — '${line#OVERLAY:}' is on the overlay list (private to this install; it never goes to the code plane)"; hit=1 ;;
      BADPATH:*) _cpp_err "$verb: REFUSED — '${line#BADPATH:}' is not a clean repo-relative path"; hit=1 ;;
      TOOMANYSTAR:*) _cpp_err "$verb: REFUSED — overlay entry '${line#TOOMANYSTAR:}' has too many '*' wildcards in one path segment (limit 4); simplify the entry"; hit=1 ;;
      TOOMANY:*) _cpp_err "$verb: REFUSED — overlay entry '${line#TOOMANY:}' has too many '**' wildcards (limit 4 after collapsing '**/**/'); simplify the entry"; hit=1 ;;
    esac
  done <<<"$out"
  [[ "$hit" -eq 0 ]] || return 5
  return 0
}

_cpp_err() {
  echo "code-plane-pr.sh: $1" >&2
}

_cpp_resolve_commit() {
  # _cpp_resolve_commit <ref-or-flag-name> <ref-value>
  local flag="$1" ref="$2" sha
  sha="$(git rev-parse "${ref}^{commit}" 2>/dev/null)" || return 1
  printf '%s\n' "$sha"
}

_cpp_array_contains() {
  # _cpp_array_contains <needle> <haystack...>
  local needle="$1"; shift
  local e
  for e in "$@"; do
    [[ "$e" == "$needle" ]] && return 0
  done
  return 1
}

_cpp_resolve_mode() {
  # _cpp_resolve_mode <target-sha> <repo-path>
  # Reads the mode for <repo-path> from <target-sha> if it exists there;
  # otherwise 100644 — every derived file this script writes (a mirror, the
  # manifest) is plain text, never executable, so there is no local-file
  # executable bit to fall back on the way the main pairs loop does for a
  # genuinely new caller-supplied file.
  local target_sha="$1" repo_path="$2" line mode
  line="$(git ls-tree "$target_sha" -- "$repo_path" 2>/dev/null)"
  if [[ -n "$line" ]]; then
    read -r mode _type _blob _rest <<<"$line"
    printf '%s\n' "$mode"
  else
    printf '100644\n'
  fi
}

_cpp_twin_allowlisted() {
  # _cpp_twin_allowlisted <dtree> <family> <name>
  local dtree="$1" family="$2" name="$3"
  local allowlist="$dtree/scripts/ci/twin-divergence-allowlist.json"
  [[ -f "$allowlist" ]] || return 1
  python3 -c '
import json, sys

allowlist_path, family, name = sys.argv[1:4]
try:
    data = json.load(open(allowlist_path))
except Exception:
    sys.exit(1)
key = family + ":" + name
for e in data.get("entries", []):
    if isinstance(e, dict) and e.get("pair") == key:
        sys.exit(0)
sys.exit(1)
' "$allowlist" "$family" "$name"
}

_cpp_apply_derived() {
  # _cpp_apply_derived <idx> <target-sha> <dtree> <repo-path> <content-file> <already-written 0|1>
  # Stages <content-file>'s bytes at <repo-path> in both the git index <idx>
  # and the scratch tree <dtree> (so a later guard run sees the regenerated
  # content), unless <dtree>/<repo-path> already matches byte-for-byte.
  # Prints one of: "" (no-op), "regenerated", "replaced" — or "ERROR".
  local idx="$1" target_sha="$2" dtree="$3" repo_path="$4" content_file="$5" already="$6"
  local dest="$dtree/$repo_path"
  if [[ -f "$dest" ]] && cmp -s "$dest" "$content_file"; then
    printf '\n'
    return 0
  fi
  mkdir -p "$(dirname "$dest")" || { printf 'ERROR\n'; return 1; }
  cp "$content_file" "$dest" || { printf 'ERROR\n'; return 1; }
  local mode blob
  mode="$(_cpp_resolve_mode "$target_sha" "$repo_path")"
  blob="$(git hash-object -w "$content_file" 2>/dev/null)" || { printf 'ERROR\n'; return 1; }
  if ! GIT_INDEX_FILE="$idx" git update-index --add --cacheinfo "$mode,$blob,$repo_path" 2>/dev/null; then
    printf 'ERROR\n'
    return 1
  fi
  if [[ "$already" == "1" ]]; then
    printf 'replaced\n'
  else
    printf 'regenerated\n'
  fi
}

_cpp_run_guards() {
  # _cpp_run_guards <dtree>
  # Runs the three CI guards that check derived files against <dtree>.
  # Returns 0 if nothing refuses (a guard absent from <dtree> is a NOTE and
  # is skipped; ruff-ratchet.py exiting anything other than 0 or 1 is a
  # WARN, not a refusal). Returns 5 if any guard refuses.
  local dtree="$1" refused=0 out rc l

  local mg="$dtree/scripts/ci/engine-manifest-guard.py"
  if [[ -f "$mg" ]]; then
    out="$(python3 "$mg" 2>&1)"; rc=$?
    if [[ "$rc" -ne 0 ]]; then
      _cpp_err "build: guard refused: engine-manifest-guard.py (exit $rc)"
      while IFS= read -r l; do _cpp_err "build:   $l"; done <<<"$out"
      refused=1
    fi
  else
    _cpp_err "build: NOTE: scripts/ci/engine-manifest-guard.py absent from the materialized tree — skipped"
  fi

  local tg="$dtree/scripts/ci/commands-twin-divergence-guard.sh"
  if [[ -f "$tg" ]]; then
    out="$(bash "$tg" 2>&1)"; rc=$?
    if [[ "$rc" -ne 0 ]]; then
      _cpp_err "build: guard refused: commands-twin-divergence-guard.sh (exit $rc)"
      while IFS= read -r l; do _cpp_err "build:   $l"; done <<<"$out"
      refused=1
    fi
  else
    _cpp_err "build: NOTE: scripts/ci/commands-twin-divergence-guard.sh absent from the materialized tree — skipped"
  fi

  local rr="$dtree/scripts/ci/ruff-ratchet.py"
  if [[ -f "$rr" ]]; then
    out="$(python3 "$rr" 2>&1)"; rc=$?
    if [[ "$rc" -eq 1 ]]; then
      _cpp_err "build: guard refused: ruff-ratchet.py (exit $rc)"
      while IFS= read -r l; do _cpp_err "build:   $l"; done <<<"$out"
      refused=1
    elif [[ "$rc" -ne 0 ]]; then
      _cpp_err "build: WARN: ruff-ratchet.py did not run cleanly (exit $rc) — treated as advisory, not a refusal"
      while IFS= read -r l; do _cpp_err "build:   $l"; done <<<"$out"
    fi
  else
    _cpp_err "build: NOTE: scripts/ci/ruff-ratchet.py absent from the materialized tree — skipped"
  fi

  [[ "$refused" -eq 0 ]]
}

_cpp_materialize_git_index() {
  # _cpp_materialize_git_index <dtree> <tree-sha>
  # Turns the already-populated <dtree> (files already on disk, matching
  # <tree-sha> byte for byte — see _cpp_regenerate_derived_files) into a
  # minimal, disposable git repo whose INDEX also matches <tree-sha>, so a
  # `git ls-files`-based guard run from <dtree> sees a real subject set
  # instead of "not a git repository" (D#2622). Built from `git init` + an
  # objects/info/alternates file pointing at this process's own object
  # store + `git read-tree` — none of the seven verbs (checkout/switch/
  # branch/reset/clean/worktree/restore) this script is never allowed to
  # touch, and it only ever READS through the alternates file, never writes
  # back into the source object store through it. <dtree>'s working-tree
  # files are left exactly as they are; read-tree touches only the new
  # .git/index. Returns 2 on any failure.
  local dtree="$1" tree_sha="$2" common_dir
  common_dir="$(git rev-parse --git-common-dir 2>/dev/null)" || {
    _cpp_err "build: derived-files: could not resolve this process's own git dir for the guard index"
    return 2
  }
  common_dir="$(cd "$common_dir" 2>/dev/null && pwd)" || {
    _cpp_err "build: derived-files: could not resolve an absolute path for '$common_dir'"
    return 2
  }
  if ! git init -q "$dtree" 2>/dev/null; then
    _cpp_err "build: derived-files: git init failed while materializing the guard index at $dtree"
    return 2
  fi
  if ! mkdir -p "$dtree/.git/objects/info" 2>/dev/null; then
    _cpp_err "build: derived-files: could not create $dtree/.git/objects/info"
    return 2
  fi
  printf '%s\n' "$common_dir/objects" >"$dtree/.git/objects/info/alternates"
  if ! git -C "$dtree" read-tree "$tree_sha" 2>/dev/null; then
    _cpp_err "build: derived-files: git read-tree failed while materializing the guard index"
    return 2
  fi
  return 0
}

_cpp_run_full_guards() {
  # _cpp_run_full_guards <dtree> <code-repo>
  # Runs scripts/ci/run-guards.sh from <dtree> — which must already carry a
  # git index matching the tree, via _cpp_materialize_git_index — covering
  # behavioural guards (D#2622), not just the three derived-file guards
  # _cpp_run_guards checks above.
  #
  # <code-repo> is a plain string the CALLER resolved before calling `build`
  # (the same way it resolves the repo it opens the PR against — see
  # scripts/lib/repo-resolve.sh's _resolve_code_repo, run from the caller's
  # own checkout) and passed in via --code-repo. This function does not
  # resolve a repo slug itself and does not read this shell's own
  # AUTONOMOUS_TEAM_REPO: the materialized tree ships no
  # .autonomous-team/config.json (the code plane never carries one), so a
  # tree-local resolution can never succeed there, and falling back to
  # whatever the calling shell happened to have exported would run the
  # guards against an unrelated repo with no signal that it happened (the
  # bug this replaces, D#2622 fix round 1). AUTONOMOUS_TEAM_STATE_DIR always
  # points at a private scratch dir under the build's own scratch, never the
  # operator's real state dir. Bounded at 300s; a timeout is a refusal, not
  # a pass. Relays run-guards.sh's own stdout/stderr onto this script's
  # stderr, prefixed. Returns 0 on a clean run (or a NOTE-skip when the
  # runner is absent from <dtree>), 2 if the runner is present but
  # <code-repo> is empty, 5 if the runner fails or times out.
  local dtree="$1" code_repo="$2"
  local runner="$dtree/scripts/ci/run-guards.sh"
  if [[ ! -f "$runner" ]]; then
    _cpp_err "build: NOTE: scripts/ci/run-guards.sh absent from the materialized tree — full guard run skipped"
    return 0
  fi

  if [[ -z "$code_repo" ]]; then
    _cpp_err "build: REFUSED — scripts/ci/run-guards.sh is present in the tree but no --code-repo was supplied; the code plane ships no .autonomous-team/config.json, so this step cannot resolve one from the tree itself. Pass --code-repo <owner/name>, resolved by the caller the same way it resolves the repo to open the PR — this step never falls back to its own shell's AUTONOMOUS_TEAM_REPO."
    return 2
  fi

  local guard_state_dir
  guard_state_dir="$(dirname "$dtree")/guard-state"
  if ! mkdir -p "$guard_state_dir" 2>/dev/null; then
    _cpp_err "build: derived-files: could not create $guard_state_dir"
    return 2
  fi

  local out rc l
  out="$(cd "$dtree" && AUTONOMOUS_TEAM_REPO="$code_repo" AUTONOMOUS_TEAM_STATE_DIR="$guard_state_dir" \
    timeout --kill-after=5s 300 bash scripts/ci/run-guards.sh 2>&1)"
  rc=$?

  while IFS= read -r l; do _cpp_err "build:   $l"; done <<<"$out"

  if [[ "$rc" -ne 0 ]]; then
    _cpp_err "build: REFUSED — scripts/ci/run-guards.sh failed against the tree about to be committed (exit $rc); see the guard: lines above"
    return 5
  fi
  return 0
}

_cpp_regenerate_derived_files() {
  # _cpp_regenerate_derived_files <idx> <target-sha> <tree-sha> <dtree> <written-paths-file>
  # Extracts <tree-sha> into <dtree>, regenerates the agents/ and commands/
  # mirrors and engine/manifest.json, staging changes into <idx> and onto
  # disk under <dtree>. Prints regenerated-or-replaced repo paths (one per
  # line, "regenerated" ones only) to stdout on success. Returns 2 on a
  # hard failure (nothing usable to build from), 5 on a guard/bounds
  # refusal, 0 on success (including "nothing to do").
  local idx="$1" target_sha="$2" tree_sha="$3" dtree="$4" written_file="$5"
  local -a written_set=()
  local wline
  while IFS= read -r wline; do
    [[ -n "$wline" ]] && written_set+=("$wline")
  done <"$written_file"

  local scratch
  scratch="$(dirname "$dtree")"

  mkdir -p "$dtree" || { _cpp_err "build: derived-files: mkdir $dtree failed"; return 2; }
  if ! git archive "$tree_sha" | tar -x -C "$dtree"; then
    _cpp_err "build: derived-files: git archive | tar -x failed for tree $tree_sha"
    return 2
  fi

  local -a regenerated_paths=()

  # ── mirrors: agents/ and commands/ ──────────────────────────────────────
  # Each family's regeneration is gated independently: the "agents" family
  # needs scripts/lib/agents-plugin-mirror.sh to run the generator; the
  # "commands" family is a plain byte copy and needs nothing beyond the
  # source file itself. A fixture (or an old --target-ref) missing the
  # agents generator must not also silently skip the unrelated commands
  # family, and vice versa.
  local wp family mname mirror_path already result content_tmp e
  for wp in "${written_set[@]}"; do
    family=""
    case "$wp" in
      .claude/agents/*.md)
        family="agents"; mname="$(basename "$wp")"; mirror_path="agents/$mname" ;;
      .claude/commands/*.md)
        family="commands"; mname="$(basename "$wp")"; mirror_path="commands/$mname" ;;
      *) continue ;;
    esac
    if [[ "$family" == "agents" && ! -f "$dtree/scripts/lib/agents-plugin-mirror.sh" ]]; then
      _cpp_err "build: NOTE: scripts/lib/agents-plugin-mirror.sh absent from the materialized tree — $mirror_path not regenerated"
      continue
    fi
    if _cpp_twin_allowlisted "$dtree" "$family" "$mname"; then
      _cpp_err "build: NOTE: $mirror_path is an allowlisted deliberate variant — not regenerated"
      continue
    fi
    content_tmp="$scratch/derived-$family-$mname"
    if [[ "$family" == "agents" ]]; then
      if ! bash "$dtree/scripts/lib/agents-plugin-mirror.sh" "$dtree/.claude/agents/$mname" >"$content_tmp" 2>"$scratch/derived-err"; then
        _cpp_err "build: derived-files: agents-plugin-mirror.sh failed for $mname: $(cat "$scratch/derived-err")"
        return 2
      fi
    else
      if ! cp "$dtree/.claude/commands/$mname" "$content_tmp" 2>/dev/null; then
        _cpp_err "build: derived-files: could not read $dtree/.claude/commands/$mname"
        return 2
      fi
    fi
    already=0
    _cpp_array_contains "$mirror_path" "${written_set[@]}" && already=1
    result="$(_cpp_apply_derived "$idx" "$target_sha" "$dtree" "$mirror_path" "$content_tmp" "$already")"
    case "$result" in
      regenerated)
        regenerated_paths+=("$mirror_path")
        _cpp_err "build: regenerated $mirror_path (from .claude/$family/$mname)"
        ;;
      replaced)
        _cpp_err "build: replaced $mirror_path with the regenerated content (from .claude/$family/$mname) — the caller-supplied copy was stale"
        ;;
      ERROR)
        _cpp_err "build: derived-files: failed to stage $mirror_path"
        return 2
        ;;
      *) : ;;
    esac
  done

  # ── engine/manifest.json ─────────────────────────────────────────────────
  if [[ -f "$dtree/scripts/engine-sync/manifest.py" ]]; then
    local old_manifest="$scratch/manifest-old.json"
    if [[ -f "$dtree/engine/manifest.json" ]]; then
      cp "$dtree/engine/manifest.json" "$old_manifest"
    else
      printf '{}' >"$old_manifest"
    fi

    local gen_out gen_rc
    gen_out="$(python3 "$dtree/scripts/engine-sync/manifest.py" generate 2>&1)"
    gen_rc=$?
    if [[ "$gen_rc" -ne 0 ]]; then
      _cpp_err "build: derived-files: manifest.py generate failed (exit $gen_rc): $gen_out"
      return 2
    fi

    local allowed_file="$scratch/manifest-allowed.txt"
    { printf '%s\n' "${written_set[@]}"; printf '%s\n' "${regenerated_paths[@]}"; } >"$allowed_file"
    local written_file2="$scratch/manifest-written.txt"
    printf '%s\n' "${written_set[@]}" >"$written_file2"

    local check_out
    check_out="$(python3 - "$old_manifest" "$dtree/engine/manifest.json" "$allowed_file" "$written_file2" <<'PYEOF'
import json
import sys

old_path, new_path, allowed_path, written_path = sys.argv[1:5]
old = json.load(open(old_path)).get("files", {})
new = json.load(open(new_path)).get("files", {})
allowed = {l.strip() for l in open(allowed_path) if l.strip()}
written = {l.strip() for l in open(written_path) if l.strip()}

changed = {k for k in set(old) | set(new) if old.get(k) != new.get(k)}
for p in sorted(changed - allowed):
    print(f"OUTSIDE:{p}")
for p in sorted(changed & written):
    print(f"TRIGGER:{p}")
PYEOF
)"

    local outside triggers
    outside="$(printf '%s\n' "$check_out" | grep '^OUTSIDE:' | sed 's/^OUTSIDE://')"
    triggers="$(printf '%s\n' "$check_out" | grep '^TRIGGER:' | sed 's/^TRIGGER://')"

    if [[ -n "$outside" ]]; then
      _cpp_err "build: derived-files: regenerating engine/manifest.json would change an entry outside the requested write set:"
      while IFS= read -r p; do
        [[ -n "$p" ]] && _cpp_err "build:   $p"
      done <<<"$outside"
      return 5
    fi

    if cmp -s "$old_manifest" "$dtree/engine/manifest.json"; then
      : # unchanged — quiet, no-op
    else
      local already=0
      _cpp_array_contains "engine/manifest.json" "${written_set[@]}" && already=1
      local mode blob
      mode="$(_cpp_resolve_mode "$target_sha" "engine/manifest.json")"
      blob="$(git hash-object -w "$dtree/engine/manifest.json" 2>/dev/null)" || {
        _cpp_err "build: derived-files: hash-object failed for engine/manifest.json"
        return 2
      }
      if ! GIT_INDEX_FILE="$idx" git update-index --add --cacheinfo "$mode,$blob,engine/manifest.json" 2>/dev/null; then
        _cpp_err "build: derived-files: failed to stage engine/manifest.json"
        return 2
      fi
      if [[ "$already" == "1" ]]; then
        _cpp_err "build: replaced engine/manifest.json with the regenerated content — the caller-supplied copy was stale"
      else
        regenerated_paths+=("engine/manifest.json")
        _cpp_err "build: regenerated engine/manifest.json ($(printf '%s ' $triggers))"
      fi
    fi
  fi

  printf '%s\n' "${regenerated_paths[@]}"
  return 0
}

# ── build ─────────────────────────────────────────────────────────────────────

# _cpp_merged_ok <path> <base-blob> <target-blob> <file> <--merged paths...> — the
# caller named <path>, and a three-way merge of target, base and the file is
# clean and gives the file: it already holds the target's change.
_cpp_merged_ok() {
  local path="$1" base="$2" target="$3" file="$4" m named=1 dir rc=1
  shift 4
  for m in "$@"; do [[ "$m" == "$path" ]] && named=0; done
  [[ "$named" -eq 0 ]] || return 1
  dir="$(mktemp -d)" || return 1
  if git cat-file blob "$target" >"$dir/ours" && git cat-file blob "$base" >"$dir/base" \
     && git merge-file -p "$dir/ours" "$dir/base" "$file" >"$dir/out" 2>/dev/null \
     && cmp -s "$dir/out" "$file"; then
    rc=0
  fi
  rm -rf "$dir"
  return "$rc"
}

code_plane_pr_build() {
  # Read history as it is: replace refs and grafts can give a commit other parents.
  local -x GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  local -x GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'advice.graftFileDeprecated=false'"
  local base_ref="" target_ref="" branch="" message="" code_repo="" overlay_file=""
  local skip_guards_given=false skip_guards_reason=""
  local -a pairs=()
  local -a mode_specs=()
  local -a dels=() merged=() allow_revert=()
  local stack="" rebasing=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --base-ref|--target-ref|--branch|--message|--code-repo|--overlay-file|--mode|--delete|--merged|--allow-revert|--stack-on|--skip-guards)
        [[ $# -ge 2 ]] || { _cpp_err "build: $1 needs a value"; return 2; } ;;
    esac
    case "$1" in
      --rebasing)     rebasing=true;     shift ;;
      --base-ref)     base_ref="$2";     shift 2 ;;
      --target-ref)   target_ref="$2";   shift 2 ;;
      --branch)       branch="$2";       shift 2 ;;
      --message)      message="$2";      shift 2 ;;
      --code-repo)    code_repo="$2";    shift 2 ;;
      --overlay-file) overlay_file="$2"; shift 2 ;;
      --mode)         mode_specs+=("$2"); shift 2 ;;
      --delete)       dels+=("$2");         shift 2 ;;
      --merged)       merged+=("$2");       shift 2 ;;
      --allow-revert) allow_revert+=("$2"); shift 2 ;;
      --stack-on)     stack="$2";        shift 2 ;;
      --skip-guards)  skip_guards_given=true; skip_guards_reason="$2"; shift 2 ;;
      --) shift; pairs+=("$@"); break ;;
      -*) _cpp_err "build: unknown flag '$1'"; return 2 ;;
      *) pairs+=("$1"); shift ;;
    esac
  done

  if [[ -z "$target_ref" || -z "$branch" || -z "$message" || $((${#pairs[@]} + ${#dels[@]})) -eq 0 ]]; then
    _cpp_err "build: --target-ref, --branch, --message and at least one PATH=LOCALFILE are required"
    return 2
  fi
  _cpp_check_branch build "$branch" || return $?
  local pair
  local -a pair_paths=()
  for pair in "${pairs[@]}"; do pair_paths+=("${pair%%=*}"); done
  local listed named one
  for named in "${dels[@]}"; do
    for one in "${pair_paths[@]}"; do
      if [[ "$one" == "$named" ]]; then
        _cpp_err "build: '$named' is both listed and deleted — refusing"
        return 2
      fi
    done
  done
  pair_paths+=("${dels[@]}")
  for named in "${merged[@]}" "${allow_revert[@]}"; do
    listed=false
    for one in "${pair_paths[@]}"; do [[ "$one" == "$named" ]] && listed=true; done
    if [[ "$listed" != true ]]; then
      _cpp_err "build: --merged/--allow-revert '$named' is not one of the listed or deleted files"
      return 2
    fi
  done
  # The checkout's own list always holds; a named one is checked on top of it.
  _cpp_check_overlay build "" "${pair_paths[@]}" || return $?
  if [[ -n "$overlay_file" ]]; then
    if [[ ! -e "$overlay_file" ]]; then
      _cpp_err "build: REFUSED — overlay list '$overlay_file' does not exist"
      return 5
    fi
    _cpp_check_overlay build "$overlay_file" "${pair_paths[@]}" || return $?
  fi
  if [[ -z "$base_ref" ]]; then
    _cpp_err "build: --base-ref is required — pass the sha 'extract' printed on stderr for the tree you started from, or --target-ref's own value again if you genuinely have no prior base"
    return 2
  fi
  if [[ "$skip_guards_given" == true && -z "$skip_guards_reason" ]]; then
    _cpp_err "build: --skip-guards requires a non-empty reason"
    return 2
  fi
  if [[ -n "$code_repo" ]]; then
    if [[ ! "$code_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
      _cpp_err "build: --code-repo '$code_repo' is not an owner/name slug"
      return 2
    fi
    local cpp_repo_owner="${code_repo%%/*}" cpp_repo_name="${code_repo#*/}"
    if [[ "$cpp_repo_owner" == "." || "$cpp_repo_owner" == ".." \
       || "$cpp_repo_name" == "." || "$cpp_repo_name" == ".." ]]; then
      _cpp_err "build: --code-repo '$code_repo' is not an owner/name slug"
      return 2
    fi
  fi

  # ── --mode overrides: parse, validate value, reject conflicting duplicates,
  # then require each overridden path to be one of the PATH=LOCALFILE pairs
  # actually being written. Never inferred from the local file's bit.
  local -A mode_overrides=()
  local mode_spec mspec_path mspec_value
  for mode_spec in "${mode_specs[@]}"; do
    mspec_path="${mode_spec%%=*}"
    mspec_value="${mode_spec#*=}"
    if [[ -z "$mspec_path" || "$mspec_path" == "$mode_spec" || -z "$mspec_value" ]]; then
      _cpp_err "build: --mode expected <repo-path>=<100644|100755>, got '$mode_spec'"
      return 2
    fi
    if [[ "$mspec_value" != "100644" && "$mspec_value" != "100755" ]]; then
      _cpp_err "build: --mode value must be 100644 or 100755, got '$mspec_value' for '$mspec_path'"
      return 2
    fi
    if [[ -n "${mode_overrides[$mspec_path]+set}" && "${mode_overrides[$mspec_path]}" != "$mspec_value" ]]; then
      _cpp_err "build: --mode given twice for '$mspec_path' with conflicting values"
      return 2
    fi
    mode_overrides["$mspec_path"]="$mspec_value"
  done
  if [[ "${#mode_overrides[@]}" -gt 0 ]]; then
    local -A cpp_written_paths=()
    local cpp_pair cpp_pair_path
    for cpp_pair in "${pairs[@]}"; do
      cpp_pair_path="${cpp_pair%%=*}"
      [[ -n "$cpp_pair_path" && "$cpp_pair_path" != "$cpp_pair" ]] && cpp_written_paths["$cpp_pair_path"]=1
    done
    local mkey
    for mkey in "${!mode_overrides[@]}"; do
      if [[ -z "${cpp_written_paths[$mkey]+set}" ]]; then
        _cpp_err "build: --mode '$mkey=${mode_overrides[$mkey]}' targets a path that is not being written"
        return 2
      fi
    done
  fi

  local target_sha base_sha
  target_sha="$(_cpp_resolve_commit target-ref "$target_ref")" || {
    _cpp_err "build: cannot resolve --target-ref '$target_ref'"
    return 2
  }
  base_sha="$(_cpp_resolve_commit base-ref "$base_ref")" || {
    _cpp_err "build: cannot resolve --base-ref '$base_ref'"
    return 2
  }

  local scratch
  scratch="$(mktemp -d)" || {
    _cpp_err "build: mktemp -d failed"
    return 2
  }
  local idx="$scratch/index"

  if ! GIT_INDEX_FILE="$idx" git read-tree "$target_sha" 2>/dev/null; then
    _cpp_err "build: git read-tree failed for '$target_sha'"
    rm -rf "$scratch"
    return 2
  fi

  local pair repo_path local_file mode line target_blob
  local base_line base_blob
  local -a written_paths=()

  for pair in "${pairs[@]}"; do
    repo_path="${pair%%=*}"
    local_file="${pair#*=}"
    if [[ -z "$repo_path" || "$repo_path" == "$pair" ]]; then
      _cpp_err "build: expected PATH=LOCALFILE, got '$pair'"
      rm -rf "$scratch"
      return 2
    fi
    if [[ ! -f "$local_file" ]]; then
      _cpp_err "build: local file not found: $local_file"
      rm -rf "$scratch"
      return 2
    fi

    line="$(git ls-tree "$target_sha" -- "$repo_path")"
    if [[ -n "$line" ]]; then
      read -r mode _type target_blob _rest <<<"$line"
      if [[ "$base_sha" != "$target_sha" ]]; then
        base_line="$(git ls-tree "$base_sha" -- "$repo_path")"
        if [[ -n "$base_line" ]]; then
          read -r _bmode _btype base_blob _brest <<<"$base_line"
          if [[ "$base_blob" != "$target_blob" ]] \
             && ! _cpp_merged_ok "$repo_path" "$base_blob" "$target_blob" "$local_file" "${merged[@]}"; then
            _cpp_err "build: diverged: $repo_path base=${base_blob:0:7} target=${target_blob:0:7}"
            rm -rf "$scratch"
            return 3
          fi
        elif [[ "$(git hash-object "$local_file" 2>/dev/null)" != "$target_blob" ]]; then
          # The target added this path since --base-ref, with other content.
          _cpp_err "build: diverged: $repo_path base=absent target=${target_blob:0:7}"
          rm -rf "$scratch"
          return 3
        fi
      fi
    else
      if [[ "$base_sha" != "$target_sha" ]]; then
        base_line="$(git ls-tree "$base_sha" -- "$repo_path")"
        if [[ -n "$base_line" ]]; then
          # The target deleted this path since --base-ref: writing it would
          # bring it back.
          read -r _bmode _btype base_blob _brest <<<"$base_line"
          _cpp_err "build: diverged: $repo_path base=${base_blob:0:7} target=absent"
          rm -rf "$scratch"
          return 3
        fi
      fi
      # New path — nothing to read from --target-ref. Not a guess: read the
      # one piece of real information available, the local source file's own
      # executable bit, rather than defaulting blind.
      if [[ -x "$local_file" ]]; then
        mode="100755"
      else
        mode="100644"
      fi
    fi

    if [[ -n "${mode_overrides[$repo_path]+set}" ]]; then
      mode="${mode_overrides[$repo_path]}"
    fi

    local blob
    blob="$(git hash-object -w "$local_file" 2>/dev/null)" || {
      _cpp_err "build: hash-object failed for $local_file"
      rm -rf "$scratch"
      return 2
    }
    if ! GIT_INDEX_FILE="$idx" git update-index --add --cacheinfo "$mode,$blob,$repo_path" 2>/dev/null; then
      _cpp_err "build: update-index failed for $repo_path"
      rm -rf "$scratch"
      return 2
    fi
    written_paths+=("$repo_path")
  done

  local del_path del_line
  for del_path in "${dels[@]}"; do
    if [[ "$del_path" == */ || "$(git cat-file -t "${target_sha}:${del_path}" 2>/dev/null)" == tree ]]; then
      _cpp_err "build: --delete: '$del_path' is a folder — name each file to delete"
      rm -rf "$scratch"
      return 2
    fi
    del_line="$(git ls-tree "$target_sha" -- "$del_path")"
    read -r _mode _type target_blob _rest <<<"$del_line"
    if [[ -z "$del_line" || "$_type" != blob ]]; then
      _cpp_err "build: --delete: '$del_path' is not a file on --target-ref — nothing to delete"
      rm -rf "$scratch"
      return 2
    fi
    if [[ "$base_sha" != "$target_sha" ]]; then
      base_blob="$(git rev-parse -q --verify "${base_sha}:${del_path}" || true)"
      if [[ "$base_blob" != "$target_blob" ]]; then
        _cpp_err "build: diverged: $del_path base=${base_blob:0:7} target=${target_blob:0:7} (the deletion would drop someone else's change)"
        rm -rf "$scratch"
        return 3
      fi
    fi
    if ! GIT_INDEX_FILE="$idx" git update-index --force-remove -- "$del_path" 2>/dev/null; then
      _cpp_err "build: could not remove $del_path"
      rm -rf "$scratch"
      return 2
    fi
    written_paths+=("$del_path")
  done

  # A project that mirrors: --target-ref is the public tip of now, and a rebuild
  # drops nothing the base gained.
  local default_branch guard_rc=0 ar
  local -a guard_args=()
  for ar in "${allow_revert[@]}"; do guard_args+=(--allow-revert "$ar"); done
  guard_args+=(--)
  guard_args+=("${pairs[@]}")
  for del_path in "${dels[@]}"; do guard_args+=("$del_path=/dev/null"); done
  default_branch="$(_cpp_default_ref)"
  if [[ -n "$stack" ]]; then
    # Only a mirroring project answers; no answer refuses.
    local stack_tip
    stack_tip="$(_cpp_plane_lib plane-build.sh stack-tip "$stack" "${default_branch#code-plane/}")" || guard_rc=$?
    if [[ "$guard_rc" -ne 0 || -z "$stack_tip" ]]; then
      _cpp_err "build: REFUSED — cannot stack on '$stack'"
      rm -rf "$scratch"
      return "$((guard_rc == 0 ? 5 : guard_rc))"
    fi
    guard_args=(--stack-on "$stack" "${guard_args[@]}")
  fi
  [[ "$rebasing" != true ]] || guard_args=(--rebasing "${guard_args[@]}")
  _cpp_plane_lib plane-build.sh guard "$target_sha" "$branch" "${default_branch#code-plane/}" "${guard_args[@]}" || guard_rc=$?
  if [[ "$guard_rc" -ne 0 ]]; then
    rm -rf "$scratch"
    return "$guard_rc"
  fi

  local tree
  tree="$(GIT_INDEX_FILE="$idx" git write-tree 2>/dev/null)" || {
    _cpp_err "build: write-tree failed"
    rm -rf "$scratch"
    return 2
  }

  # ── derived-files step (D#2578) ─────────────────────────────────────────
  local -a regenerated_paths=()
  if [[ "$skip_guards_given" == true ]]; then
    _cpp_err "build: WARN --skip-guards: $skip_guards_reason (derived-files regeneration and guard checks skipped)"
  else
    local written_file="$scratch/written-paths.txt"
    printf '%s\n' "${written_paths[@]}" >"$written_file"
    local dtree="$scratch/tree"
    local regen_out regen_rc
    regen_out="$(_cpp_regenerate_derived_files "$idx" "$target_sha" "$tree" "$dtree" "$written_file")"
    regen_rc=$?
    if [[ "$regen_rc" -ne 0 ]]; then
      rm -rf "$scratch"
      return "$regen_rc"
    fi
    while IFS= read -r line; do
      [[ -n "$line" ]] && regenerated_paths+=("$line")
    done <<<"$regen_out"

    if [[ "${#regenerated_paths[@]}" -gt 0 ]]; then
      tree="$(GIT_INDEX_FILE="$idx" git write-tree 2>/dev/null)" || {
        _cpp_err "build: write-tree failed after derived-files regeneration"
        rm -rf "$scratch"
        return 2
      }
    fi

    if ! _cpp_run_guards "$dtree"; then
      _cpp_err "build: REFUSED — a derived-file guard failed against the regenerated tree; see the guard: lines above"
      rm -rf "$scratch"
      return 5
    fi

    # ── full behavioural guard suite (D#2622) — run against the exact tree
    # this build is about to commit, not the caller's checkout, not main.
    if ! _cpp_materialize_git_index "$dtree" "$tree"; then
      rm -rf "$scratch"
      return 2
    fi
    local full_guards_rc
    _cpp_run_full_guards "$dtree" "$code_repo"
    full_guards_rc=$?
    if [[ "$full_guards_rc" -ne 0 ]]; then
      rm -rf "$scratch"
      return "$full_guards_rc"
    fi
  fi

  local commit_sha
  commit_sha="$(git commit-tree "$tree" -p "$target_sha" -m "$message" 2>/dev/null)" || {
    _cpp_err "build: commit-tree failed"
    rm -rf "$scratch"
    return 2
  }

  # Self-verify scope: refuse to hand back a commit that touches anything
  # other than exactly the paths it was asked to write, union whatever the
  # derived-files step itself regenerated. Guards against a --target-ref
  # that moved further than the caller realized.
  local actual expected
  actual="$(git diff --name-only "$target_sha" "$commit_sha" | sort -u)"
  expected="$(printf '%s\n' "${written_paths[@]}" "${regenerated_paths[@]}" | sort -u)"
  if [[ "$actual" != "$expected" ]]; then
    _cpp_err "build: scope check failed — commit touches a different path set than requested"
    _cpp_err "build:   requested: $(printf '%s ' "${written_paths[@]}")"
    _cpp_err "build:   regenerated: $(printf '%s ' "${regenerated_paths[@]}")"
    _cpp_err "build:   actual:    $(printf '%s ' $actual)"
    rm -rf "$scratch"
    return 4
  fi

  rm -rf "$scratch"
  # A project that mirrors: a commit that would be refused at push is not handed out.
  if ! _cpp_plane_lib plane-scan.sh push "$commit_sha" "$branch"; then
    _cpp_err "build: refusing to hand back commit $commit_sha — a check of what would be published failed"
    return 5
  fi
  _cpp_err "build: parent=$target_sha branch=$branch commit=$commit_sha"
  printf '%s\n' "$commit_sha"
}

# ── extract ───────────────────────────────────────────────────────────────────

code_plane_pr_extract() {
  # The files of the commit named, never of a replacement.
  local -x GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  local ref=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ref) ref="$2"; shift 2 ;;
      -*) _cpp_err "extract: unknown flag '$1'"; return 2 ;;
      *) _cpp_err "extract: unexpected argument '$1'"; return 2 ;;
    esac
  done
  if [[ -z "$ref" ]]; then
    _cpp_err "extract: --ref is required"
    return 2
  fi

  local sha
  sha="$(_cpp_resolve_commit ref "$ref")" || {
    _cpp_err "extract: cannot resolve --ref '$ref'"
    return 2
  }
  # Carry the resolved identity out on stderr (the discipline-1 fix in
  # `build` needs a caller-supplied --base-ref; this is what a caller pins it
  # to). Stdout stays exactly the directory path — never blend the two.
  _cpp_err "extract: ref=$ref sha=$sha"

  local dir
  dir="$(mktemp -d)" || {
    _cpp_err "extract: mktemp -d failed"
    return 2
  }
  if ! git archive "$sha" | tar -x -C "$dir"; then
    _cpp_err "extract: git archive | tar -x failed for '$sha'"
    rm -rf "$dir"
    return 2
  fi
  printf '%s\n' "$dir"
}

# ── push ──────────────────────────────────────────────────────────────────────

# _cpp_net <git arguments> — a git call that talks to a remote. It never asks
# for a password, in a terminal or in a window, and cannot hang (without a
# `timeout` command there is no time limit).
_cpp_net() {
  local run=(env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true SSH_ASKPASS= SSH_ASKPASS_REQUIRE=never GCM_INTERACTIVE=never git "$@")
  command -v timeout >/dev/null 2>&1 && run=(timeout "${CPP_NET_TIMEOUT:-300}" "${run[@]}")
  "${run[@]}"
}

# A push the time limit cut off was not refused by anybody: say what happened,
# and what the repository holds now.
_cpp_push_timed_out() {
  local remote="$1" branch="$2" commit="$3" limit="${CPP_NET_TIMEOUT:-300}" heads state
  if ! heads="$(_cpp_net ls-remote "$remote" "refs/heads/${branch}" 2>/dev/null)"; then
    state="whether '$branch' changed could not be read; look before you push again"
  elif [[ "$heads" == "$commit"* ]]; then
    state="'$branch' on the code repository is at $commit: it did arrive"
  else
    state="nothing was changed on the code repository"
  fi
  _cpp_err "push: took longer than $limit seconds and was stopped; $state. To allow more time, set CPP_NET_TIMEOUT=<seconds> (default 300) and run the same push again; --force is not the remedy."
}

# _cpp_plane_lib <script> <arguments> — run a library that sits beside this
# file. A lone copy (see the header) has none: that is fine unless the project
# mirrors, where a missing check refuses.
_cpp_plane_lib() {
  local lib top common main=""
  lib="$(dirname "${BASH_SOURCE[0]}")/$1"
  shift
  if [[ -f "$lib" ]]; then
    bash "$lib" "$@"
    return
  fi
  # The same files the library would ask; any of them can say "mirrors".
  top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  [[ "$common" == */.git ]] && main="${common%/.git}"
  python3 -I -c '
import json, os, sys
# Named more than once, any value that is not false counts.
def pairs(items):
    data = dict(items)
    said = [v for k, v in items if k == "plane_mirror"]
    if any(v is not False for v in said):
        data["plane_mirror"] = True
    return data
for path in sys.argv[1:]:
    if path and os.path.exists(path):
        try:
            with open(path) as f:
                value = json.load(f, object_pairs_hook=pairs).get("plane_mirror", False)
        except (OSError, ValueError, AttributeError):
            sys.exit(1)
        if value is not False:
            sys.exit(1)
' "${top:+$top/.autonomous-team/config.json}" "${main:+$main/.autonomous-team/config.json}" \
    "${AUTONOMOUS_TEAM_CONFIG:-}" && return 0
  _cpp_err "this project mirrors (plane_mirror, or its config cannot be read) and $lib is missing beside this copy — refusing"
  return 5
}

# _cpp_remote_is_code <remote> <owner/name> — every push and fetch address of
# the remote is the code repository, and in a mirroring project on its host.
_cpp_remote_is_code() {
  local remote="$1" code="$2" urls url
  if ! urls="$(git remote get-url --push --all "$remote" 2>/dev/null && git remote get-url "$remote" 2>/dev/null)"; then
    _cpp_err "push: '$remote' is not a configured git remote — refusing"
    return 1
  fi
  while IFS= read -r url; do
    if ! [[ "$url" =~ [:/]"$code"(\.git)?/?$ ]]; then
      # The address is not printed: it can carry a token.
      _cpp_err "push: an address of remote '$remote' is not the code repository ($code) — refusing"
      return 1
    fi
  done <<<"$urls"
  # A project that mirrors also pins the host (run, not sourced: see item 12).
  _cpp_plane_lib plane-parity.sh push-host "$remote" || return 1
}


# _cpp_require_public_parent <remote> <sha> — a push sends the commit and every
# ancestor the remote does not have, so private history must not be one of them.
# <remote> must be the code repository both ways, and <sha> must be exactly one
# commit on top of its freshly fetched default branch. 1 refused, 7 fetch failed.
_cpp_require_public_parent() {
  local remote="$1" sha="$2" code branch ref
  local fix="for a review fix, build again with --target-ref <default-ref>, list every file the pull request changes, and push --force"
  local -a parents=()
  code="$(_cpp_config_get code_repo)"
  if [[ -z "$code" ]]; then
    _cpp_err "push: code_repo is not set in .autonomous-team/config.json — cannot tell which repository is the code repository; refusing"
    return 1
  fi
  _cpp_remote_is_code "$remote" "$code" || return 1
  branch="$(_cpp_default_ref)"; branch="${branch#code-plane/}"
  ref="refs/remotes/${remote}/${branch}"
  if ! _cpp_net fetch --quiet "$remote" "+refs/heads/${branch}:${ref}" 2>/dev/null; then
    _cpp_err "push: could not fetch $branch from the code repository — refusing"
    return 7
  fi
  read -ra parents < <(git rev-list --parents -n1 "$sha")
  if [[ "${#parents[@]}" -ne 2 ]]; then
    _cpp_err "push: the commit must have exactly one parent — refusing; $fix"
    return 1
  fi
  if [[ -n "${3:-}" ]]; then
    local tip
    tip="$(_cpp_plane_lib plane-build.sh stack-tip "$3" "$branch")" || return $?
    if [[ -z "$tip" || "${parents[1]}" != "$tip" ]]; then
      _cpp_err "push: the commit's parent is not the current tip of the stack parent '$3' — build on its fresh tip; refusing"
      return 1
    fi
    return 0
  fi
  if ! git merge-base --is-ancestor "${parents[1]}" "$ref"; then
    _cpp_err "push: the commit's parent is not on the code repository's $branch — it would publish private history; refusing; $fix"
    return 1
  fi
  if [[ "$(git rev-list "$sha" --not "$ref" | wc -l)" -ne 1 ]]; then
    _cpp_err "push: the commit is not exactly one commit ahead of the code repository's $branch — refusing"
    return 1
  fi
}

code_plane_pr_push() {
  # Read history as it is: replace refs and grafts can give a commit other parents.
  local -x GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  local -x GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'advice.graftFileDeprecated=false'"
  local remote="" branch="" commit="" force=false expect="" stack=""
  local skip_guards_given=false skip_guards_reason=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --remote)      remote="$2"; shift 2 ;;
      --branch)      branch="$2"; shift 2 ;;
      --commit)      commit="$2"; shift 2 ;;
      --force)       force=true;  shift ;;
      --skip-guards) skip_guards_given=true; skip_guards_reason="$2"; shift 2 ;;
      --expect)      expect="$2"; shift 2 ;;
      --stack-on)    stack="$2"; shift 2 ;;
      -*) _cpp_err "push: unknown flag '$1'"; return 2 ;;
      *) _cpp_err "push: unexpected argument '$1'"; return 2 ;;
    esac
  done
  if [[ -z "$remote" || -z "$branch" || -z "$commit" ]]; then
    _cpp_err "push: --remote, --branch and --commit are required"
    return 2
  fi
  if [[ -n "$expect" ]] && [[ "$force" != true || ! "$expect" =~ ^[0-9a-f]{40}$ ]]; then
    _cpp_err "push: --expect takes a full commit sha and goes with --force"
    return 2
  fi
  _cpp_check_branch push "$branch" || return $?
  local default_branch
  default_branch="$(_cpp_default_ref)"
  if [[ "$branch" == "${default_branch#code-plane/}" ]]; then
    _cpp_err "push: REFUSED — '$branch' is the code repository's default branch; push your own branch and open a pull request"
    return 5
  fi
  if [[ "$skip_guards_given" == true && -z "$skip_guards_reason" ]]; then
    _cpp_err "push: --skip-guards requires a non-empty reason"
    return 2
  fi

  if [[ "$skip_guards_given" == true ]]; then
    _cpp_err "push: WARN --skip-guards: $skip_guards_reason (re-verification skipped)"
  else
    local commit_sha
    commit_sha="$(_cpp_resolve_commit commit "$commit")" || {
      _cpp_err "push: cannot resolve --commit '$commit'"
      return 2
    }
    local scratch
    scratch="$(mktemp -d)" || {
      _cpp_err "push: mktemp -d failed"
      return 2
    }
    local dtree="$scratch/tree"
    mkdir -p "$dtree"
    if ! git archive "$commit_sha" | tar -x -C "$dtree"; then
      _cpp_err "push: could not extract commit '$commit_sha' for re-verification"
      rm -rf "$scratch"
      return 2
    fi
    if ! _cpp_run_guards "$dtree"; then
      _cpp_err "push: REFUSED — the commit being pushed fails a derived-file guard; see the guard: lines above. Re-run 'build' to regenerate, or pass --skip-guards \"<reason>\" to push anyway."
      rm -rf "$scratch"
      return 5
    fi
    rm -rf "$scratch"
  fi

  # Checked and pushed by sha, so what was checked is what goes out. Not
  # skipped by --skip-guards.
  commit="$(_cpp_resolve_commit commit "$commit")" || {
    _cpp_err "push: cannot resolve --commit"
    return 2
  }
  if [[ -n "$stack" && "$stack" == "$branch" ]]; then
    _cpp_err "push: a branch cannot be stacked on itself"
    return 2
  fi
  _cpp_require_public_parent "$remote" "$commit" "$stack" || return $?

  # A commit need not come from `build`, so the overlay list is checked here
  # too, on every path the commit touches (both sides of a rename).
  local -a changed=()
  local list
  list="$(mktemp)" || { _cpp_err "push: mktemp failed"; return 2; }
  if ! git diff-tree -r -z --no-renames --name-only "${commit}^" "$commit" >"$list"; then
    rm -f "$list"
    _cpp_err "push: could not list what the commit changes — refusing"
    return 1
  fi
  mapfile -d '' -t changed <"$list"
  rm -f "$list"
  _cpp_check_overlay push "" "${changed[@]}" || return $?
  # A project that mirrors also scans what goes out. Not skipped by --skip-guards.
  # The target is remembered from before: the project's own scan runs in between.
  local code_before
  code_before="$(_cpp_config_get code_repo)"
  _cpp_plane_lib plane-scan.sh push "$commit" "$branch" || return 5
  # Asked again after that scan, right before the push.
  _cpp_remote_is_code "$remote" "$code_before" || return 1

  # Every `build` starts fresh from --target-ref rather than the previous
  # round's commit (see the header comment), so a second round's commit is a
  # sibling of the first, not a descendant — plain push is never a
  # fast-forward on a second round. --force is opt-in and only ever moves
  # the caller's own PR branch, never a shared branch like main.
  #
  # The lease names the commit it expects: what this worktree last pushed
  # there (recorded below; refs/worktree/ is separate in each worktree of a
  # clone), or --expect. A bare --force-with-lease trusts the
  # tracking ref, which any fetch in this clone moves onto somebody else's push.
  local record="refs/worktree/code-plane-pr/pushed/${branch}" rc=0
  if [[ "$force" == true ]]; then
    local heads theirs author
    [[ -n "$expect" ]] || expect="$(git rev-parse -q --verify "$record" 2>/dev/null || true)"
    heads="$(_cpp_net ls-remote "$remote" "refs/heads/${branch}" 2>/dev/null)" || {
      _cpp_err "push: could not read '$branch' on the code repository — refusing"
      return 7
    }
    theirs="$(awk -v ref="refs/heads/${branch}" '$2 == ref { print $1 }' <<<"$heads")"
    # A branch this worktree pushed, or one --expect names, that is no longer there was merged or removed: a
    # forced push must not bring it back. With neither, the lease below requires that there is none.
    if [[ -z "$theirs" && -n "$expect" ]]; then
      _cpp_err "push: '$branch' is no longer on the code repository, though $expect was expected there — nothing was pushed. If it should be made again, push without --force"
      return 1
    fi
    if [[ -n "$theirs" && "$theirs" != "$expect" ]]; then
      _cpp_net fetch --quiet --no-tags "$remote" "refs/heads/${branch}" 2>/dev/null || true
      author="$(git log -1 --format=%an "$theirs" 2>/dev/null | tr -d '[:cntrl:]' | cut -c1-60 || true)"
      _cpp_err "push: '$branch' on the code repository is at $theirs by ${author:-an unknown author}, which this worktree did not push — nothing was overwritten. git fetch $remote $branch, take what is there into your files, add --expect $theirs to the push, then build and push --force again"
      return 1
    fi
    _cpp_net push --no-follow-tags --force-with-lease="refs/heads/${branch}:${expect}" "$remote" "${commit}:refs/heads/${branch}" || {
      rc=$?
      [[ "$rc" -ne 124 ]] || { _cpp_push_timed_out "$remote" "$branch" "$commit"; return "$rc"; }
      _cpp_err "push: the forced push was refused and nothing was overwritten. git fetch $remote $branch, take what is there into your files, then build and push --force again"
      return "$rc"
    }
  else
    _cpp_net push --no-follow-tags "$remote" "${commit}:refs/heads/${branch}" || {
      rc=$?
      [[ "$rc" -ne 124 ]] || { _cpp_push_timed_out "$remote" "$branch" "$commit"; return "$rc"; }
      _cpp_err "push: the push was rejected. For a review fix, build again with --target-ref <default-ref>, list every file the pull request changes, and push --force"
      return "$rc"
    }
  fi
  git update-ref "$record" "$commit" 2>/dev/null \
    || _cpp_err "push: WARN pushed, but could not record it; the next --force push will ask for --expect"
}

# ── dispatcher ────────────────────────────────────────────────────────────────

code_plane_pr() {
  local cmd="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    build)   code_plane_pr_build "$@" ;;
    extract) code_plane_pr_extract "$@" ;;
    default-ref) _cpp_default_ref ;;
    push)    code_plane_pr_push "$@" ;;
    open)
      _cpp_plane_lib plane-open.sh "$@" || return $?
      # A lone copy in a project that does not mirror has run nothing.
      if [[ ! -f "$(dirname "${BASH_SOURCE[0]}")/plane-open.sh" ]]; then
        _cpp_err "open is for a project that mirrors (plane_mirror); here use build, push and gh pr create"
        return 5
      fi ;;
    scan)
      # The base must be the public tip of now, else the scan misses what the
      # pull request shows.
      local branch
      branch="$(_cpp_default_ref)"
      _cpp_plane_lib plane-build.sh fresh "${2:?base}" "${branch#code-plane/}" || return $?
      _cpp_plane_lib plane-scan.sh commit "$@" ;;
    ""|help|-h|--help) code_plane_pr_usage ;;
    *) _cpp_err "unknown command '$cmd'"; code_plane_pr_usage; return 2 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  code_plane_pr "$@"
fi
