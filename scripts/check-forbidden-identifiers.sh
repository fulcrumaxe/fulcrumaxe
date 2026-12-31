#!/usr/bin/env bash
# scripts/check-forbidden-identifiers.sh — pre-push forbidden-identifier scan.
#
# D#2348 PR-g. `open-source/export.sh` used to run a forbidden-identifier
# scan on the way out, and nothing was published until it passed. Once
# development happens in the public repo that door is gone, and a
# `pull_request` CI job is not a replacement: a pull_request job runs after
# the branch is already pushed, and on a public repo that branch is
# world-readable the moment it lands. So this fires PRE-PUSH, from
# run_always_gates() in scripts/lib/preflight-common.sh — the same function
# executors run locally and the `preflight` CI job runs. One mechanism, two
# invocation points; this file adds no third.
#
# WHAT THIS IS. A guardrail, not a security boundary. It is bypassable —
# skip preflight, or push without running it, and nothing here fires. The
# actor it exists for is our own executor making a mistake, not an
# adversary. Same framing as CLAUDE.md's "hooks/ is a Guardrail, Not a
# Security Boundary".
#
# DATA SOURCE. Every pattern and every allowlist entry is read at runtime
# from open-source/IDENTIFIER-RULES.txt — the SAME file export.sh's rewrite
# pass and open-source/checks/identifier-gate.sh read (D#1837). No pattern
# literal is duplicated into this script or into preflight-common.sh. That
# is the point: a copied pattern list drifts, and a gate checking a stale
# copy of the rules is worse than no gate.
#
# SCOPE — ADDED LINES, NOT THE WHOLE TREE. This scans lines the working
# tree ADDS relative to a base ref, not every tracked file. Two reasons,
# both measured rather than assumed (host nixos, tracked tree at b3aeab52):
#
#   1. It matches the threat. The failure this guards against is an
#      executor writing a forbidden identifier into a commit. Scanning
#      added lines catches exactly that, and does not block a PR that
#      touches a file which already contained one for unrelated reasons.
#   2. The whole tree is not clean, and this PR cannot make it clean.
#      Outside archive/ and open-source/, the proprietary-project pattern
#      still matches 26 tracked files (fx_engine/, dashboard/, scripts/,
#      wiki/) — docstring and comment examples that export.sh's rewrite
#      pass fixed on the way out. D#2348 PR-b fixed the `tests/` half; the
#      rest is a follow-up remediation, not this gate's job. A whole-tree
#      scan here would be red on every run from the day it landed, and a
#      permanently-red gate gets disabled.
#
# ENFORCED SUBSET. Not every FORBIDDEN_PATTERNS entry is enforced pre-push.
# The rules file carries a PREPUSH_EXEMPT block naming the ones that are
# not, each with a written reason — and the default is ENFORCE: a pattern
# added to FORBIDDEN_PATTERNS is enforced here automatically unless someone
# explicitly exempts it. Every exempt line must match a FORBIDDEN_PATTERNS
# line verbatim, so editing a pattern there without editing the exemption
# is a hard failure rather than a silently stale exemption.
#
# PATH_EXEMPT. An optional rules-file block, === PATH_EXEMPT_START === ...
# === PATH_EXEMPT_END ===, of `pattern<TAB>path-prefix<TAB>reason` lines. It
# switches ONE pattern off for files under ONE directory prefix, and only in
# the working-tree scan and only for files that already exist at the diff base:
# a brand-new file under the prefix is still scanned. --commit and --text mode
# have no exemptions: what is about to be published is scanned whole. The
# pattern must be a FORBIDDEN_PATTERNS line verbatim (a stale entry is a hard
# failure), the prefix ends in "/", and the reason is required.
# --list-path-exemptions prints `filled-pattern<TAB>prefix` for a caller that
# scans a whole tree with no base.
#
# COMMIT MODE (--commit <sha> --base <ref>). Scans only the lines that
# `git diff <base> <sha>` adds, read from git objects: the working tree and the
# index are never read. For a commit about to be pushed from a private checkout
# to a public repository, so it fails closed: no path is excluded, a binary file
# and a path git has to quote are refused, a failing diff is a failure, and an
# allowlist entry is resolved against the file as it is in <sha>.
#
# TEXT MODE (--text <label>=<file>, repeatable). Scans every line of each file,
# hits named <label>:<line>. For a PR title, body or commit message. Alone it
# reads no repository state and skips the allowlist.
#
# Usage:
#   bash scripts/check-forbidden-identifiers.sh [--base <ref>]
#   bash scripts/check-forbidden-identifiers.sh --commit <sha> --base <ref>
#   bash scripts/check-forbidden-identifiers.sh --text <label>=<file> [--text ...]
#   bash scripts/check-forbidden-identifiers.sh --list-patterns
#
# Exit 0 = clean: at least one pattern was parsed and applied, every
#          allowlist entry resolved and is non-stale, and no added line
#          carries an unallowlisted hit.
# Exit 1 = one or more unallowlisted hits, a stale/malformed allowlist
#          entry, a malformed or stale exemption, an unresolved {TOKEN}, a
#          pattern that errored during the scan, or a rules file that
#          yielded zero enforceable patterns. That last case is a hard
#          failure specifically so this script can never print PASS having
#          checked nothing (same rule as identifier-gate.sh, D#1844).
# Exit 2 = usage/argument error, or the rules file is absent. The caller
#          decides whether an absent rules file is export shape (skip) or
#          rot (hard fail) — this script does not guess.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=scripts/lib/identity-resolve.sh
source "$SCRIPT_DIR/lib/identity-resolve.sh"
# shellcheck source=scripts/lib/identifier-rules-resolve.sh
source "$SCRIPT_DIR/lib/identifier-rules-resolve.sh"
RULES_FILE_CANDIDATE="$REPO_ROOT/open-source/IDENTIFIER-RULES.txt"
# A commit being scanned lives in the project's repository, which in an installed
# layout is not the folder this script sits in.
# shellcheck source=scripts/lib/project-root.sh
source "$SCRIPT_DIR/lib/project-root.sh"
GIT_ROOT="$(fx_own_project_root)"

BASE_REF=""
LIST_ONLY=0
LIST_PATH_EXEMPT=0
COMMIT_SHA=""
TEXT_SPECS=()
TEXT_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)
      BASE_REF="${2:-}"
      if [[ -z "$BASE_REF" ]]; then
        echo "error: --base requires a ref" >&2
        exit 2
      fi
      shift 2
      ;;
    --commit)
      COMMIT_SHA="${2:-}"
      if [[ -z "$COMMIT_SHA" ]]; then
        echo "error: --commit requires a sha" >&2
        exit 2
      fi
      shift 2
      ;;
    --text)
      if [[ "${2:-}" != *=* || -z "${2%%=*}" || -z "${2#*=}" ]]; then
        echo "error: --text requires <label>=<file>" >&2
        exit 2
      fi
      TEXT_SPECS+=("$2")
      shift 2
      ;;
    --list-patterns)
      LIST_ONLY=1
      shift
      ;;
    --list-path-exemptions)
      LIST_ONLY=1
      LIST_PATH_EXEMPT=1
      shift
      ;;
    -h|--help)
      sed -n '/^# Usage:/,/^# Exit 2/p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "${#TEXT_SPECS[@]}" -gt 0 && -z "$COMMIT_SHA" && -z "$BASE_REF" ]]; then TEXT_ONLY=1; fi
if [[ -n "$COMMIT_SHA" && -z "$BASE_REF" && "$LIST_ONLY" -eq 0 ]]; then
  echo "error: --commit requires --base <ref> (the commit's parent); refusing to guess a base" >&2
  exit 2
fi

# What is published is the project's, so its own rules and login come first: in
# an installed layout the folder this script sits in has none.
SELF_ROOT="$REPO_ROOT"
if [[ -n "$COMMIT_SHA" || "$TEXT_ONLY" -eq 1 ]]; then
  SELF_ROOT="$GIT_ROOT"
  if [[ -f "$GIT_ROOT/open-source/IDENTIFIER-RULES.txt" ]]; then
    REPO_ROOT="$GIT_ROOT"
    RULES_FILE_CANDIDATE="$GIT_ROOT/open-source/IDENTIFIER-RULES.txt"
  fi
fi

# D#2399: resolve through the shared state resolver instead of a bare
# [[ -f ]]. "missing" covers both no-file-at-all and a file that says
# nothing about itself; "present" and "declared-none" both proceed here,
# since this script's question (FORBIDDEN_PATTERNS) is independent of the
# IDENTITIES block that "declared-none" answers for repo-target-gate.sh.
#
# A `case` with a hard-fail default, not an `if == missing`: an `if` only
# stops on the one value it names, so anything else -- including an EMPTY
# $RULES_STATE, which is exactly what a silently-failed `source` above
# leaves it as under `set -u` with no `-e` -- falls through and proceeds.
# That is a two-state check wearing a three-state label. Every branch not
# named below is refused, not just the one this script happens to expect.
IFS=$'\t' read -r RULES_STATE RULES_FILE <<< "$(_resolve_identifier_rules_state "$RULES_FILE_CANDIDATE")"
case "$RULES_STATE" in
  present|declared-none)
    ;;
  missing)
    echo "error: rules file not found or undeclared: $RULES_FILE_CANDIDATE" >&2
    exit 2
    ;;
  *)
    echo "error: identifier-rules-resolve.sh returned an unrecognized state '$RULES_STATE' for $RULES_FILE_CANDIDATE -- refusing to proceed with an unverified rules source" >&2
    exit 2
    ;;
esac

# Paths that never reach a public push, so a hit inside them is not a leak
# and scanning them produces only false blocks.
#
# This is a SCAN scope, not the ship list, and the two are no longer the
# same thing. MANIFEST.md describes what the *export* shipped; after the
# cutover the tree itself is the artifact, and the authoritative push set is
# the owner decision recorded on D#2348 ("Owner decision — PR-l's exclusion
# set, now explicit"). wiki/ below is settled by that decision — it does not
# ship. It is NOT the "explicitly undecided" item the Discussion body lists;
# that question was answered after the body was written, and citing it as
# open would ship a pointer to something already closed.
#
# The push set also excludes dashboard_tui/, docker/, systemd/,
# verification-report/ and templates/, which are deliberately absent here.
# Measured 2026-09-04 (host nixos): none of those five, nor engine/,
# testsupport/, or the three scripts/ carve-outs below, contains a single
# hit for any of the three patterns this gate enforces. Listing them would
# change no outcome, so they are left out rather than added as inert
# entries that would then need maintaining. wiki/ is the only one of the
# newly-named exclusions that matters — it holds 5 files with hits.
#
# archive/ earns its place for a second reason: the Archive Protocol moves
# whole files under it, and a git-mv'd file reads as wholly-added in a -U0
# diff, so without this an archive move of anything containing an
# identifier would fail the gate for doing exactly what the protocol
# requires.
SCAN_EXCLUDE_PREFIXES=(
  ".autonomous-team/"
  "archive/"
  "open-source/"
  "wiki/"
  "scripts/training/"
  "scripts/serving/"
  "scripts/gemma-sandbox/"
)

is_excluded_path() {
  local p="$1" prefix
  # A commit bound for a public repository is scanned whole.
  [[ -n "$COMMIT_SHA" ]] && return 1
  for prefix in "${SCAN_EXCLUDE_PREFIXES[@]}"; do
    [[ "$p" == "$prefix"* ]] && return 0
  done
  # *.env* — credentials, per MANIFEST.md.
  [[ "$(basename -- "$p")" == *.env* ]] && return 0
  return 1
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Markers are matched by EXACT equality on the trimmed line, never by
# substring — a substring test matches the rules file's own prose about the
# markers and reopens the wrong block early, which was a live bug
# (identifier-gate.sh header, D#1844 security review, error 2).
parse_block() {
  local section="$1" in_block=0 line t
  while IFS= read -r line; do
    t="$(trim "$line")"
    if [[ "$t" == "=== ${section}_START ===" ]]; then in_block=1; continue; fi
    if [[ "$t" == "=== ${section}_END ===" ]]; then in_block=0; continue; fi
    [[ "$in_block" -eq 1 ]] || continue
    [[ -z "$t" || "$t" == \#* ]] && continue
    printf '%s\n' "$t"
  done < "$RULES_FILE"
}

HITS=0
COMMIT_ADDS=0
# Lines are read byte for byte, so that a broken UTF-8 byte cannot swallow a
# line. Each pattern is then matched twice, in the C locale and in a UTF-8 one,
# and a hit from either counts: C sees past broken bytes, UTF-8 knows that a
# letter outside ASCII is one letter ("J.rgen"). The UTF-8 locale is found by
# trying a match that only a real one makes, not by its name.
UTF8_LOCALE=""
for candidate in "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" C.UTF-8 en_US.UTF-8; do
  if [[ -n "$candidate" ]] && { printf 'J\303\274rgen\n' | LC_ALL="$candidate" grep -qE '^J[[:alpha:]]rgen$'; } 2>/dev/null; then
    UTF8_LOCALE="$candidate"
    break
  fi
done
export LC_ALL=C

# grep_either <pattern> <file> — the matching lines as "number:text" in
# GREP_OUT, each line once, from the C locale and the UTF-8 one together.
# Status as grep's; a pattern that either locale cannot read is an error.
grep_either() {
  local rc_c rc_u=1
  grep -anE -- "$1" "$2" >"$GREP_OUT" 2>"$GREP_ERR"
  rc_c=$?
  if [[ -n "$UTF8_LOCALE" ]]; then
    LC_ALL="$UTF8_LOCALE" grep -anE -- "$1" "$2" >>"$GREP_OUT" 2>>"$GREP_ERR"
    rc_u=$?
  fi
  [[ "$rc_c" -lt 2 && "$rc_u" -lt 2 ]] || return 2
  [[ "$rc_c" -eq 0 || "$rc_u" -eq 0 ]] || return 1
  sort -t: -k1,1n -u -o "$GREP_OUT" "$GREP_OUT" 2>>"$GREP_ERR" || return 2
}

# line_matches <pattern> <text> — whether either locale finds it.
line_matches() {
  grep -qaE -- "$1" <<<"$2" 2>/dev/null && return 0
  [[ -n "$UTF8_LOCALE" ]] && LC_ALL="$UTF8_LOCALE" grep -qaE -- "$1" <<<"$2" 2>/dev/null
}

# --- IDENTITIES ---
declare -A IDENTITIES
# Keys that parsed as a well-formed key=value pair but whose value was
# empty, so they were refused below rather than stored. Tracked so the
# unresolved-{TOKEN} check on FORBIDDEN_PATTERNS (further down) does not
# report the same defect a second time for the pattern that used the key.
declare -A BAD_IDENTITY_KEYS
while IFS= read -r t; do
  key="${t%%=*}"
  value="${t#*=}"
  if [[ -z "$key" || "$key" == "$t" ]]; then
    echo "FAIL: malformed IDENTITIES entry (need key=value): $t"
    HITS=$((HITS + 1))
    continue
  fi
  if [[ -z "$value" ]]; then
    # An empty value substitutes to nothing, and `grep -nE -- ""` matches
    # EVERY line — the empty-key guard above (D#1844) never covered this,
    # because it only tested the key. That turns one malformed entry into
    # the worst possible over-block instead of the parse failure it should
    # be (fail-closed, not fail-open onto everything).
    echo "FAIL: IDENTITIES entry for '$key' has an empty value — refusing to substitute it into a pattern (an empty pattern would match every line): $t"
    HITS=$((HITS + 1))
    BAD_IDENTITY_KEYS["$key"]=1
    continue
  fi
  IDENTITIES["$key"]="$value"
done < <(parse_block IDENTITIES)

fill_tokens() {
  local text="$1" key
  for key in "${!IDENTITIES[@]}"; do
    text="${text//\{$key\}/${IDENTITIES[$key]}}"
  done
  printf '%s' "$text"
}

# redact_self_login <text> — scrub the resolved {SELF_LOGIN} value out of
# text about to reach stdout/stderr. Scoped to SELF_LOGIN only: every other
# {TOKEN} here keeps printing its filled value in FAIL output exactly as
# before (that is what proves a hit at all, and this repo's own engine-side
# IDENTITIES entries never reach a public log the way a code-plane run's
# resolved SELF_LOGIN does). The FAIL emit below and the grep-stderr
# passthrough both print the FILLED pattern, and preflight-common.sh's
# run_always_gates() feeds that text straight into CI logs on the public
# code plane — without this, a failing run would republish the login this
# gate exists to keep off it, moving the disclosure from the file into logs
# instead of closing it.
redact_self_login() {
  local text="$1"
  if [[ -n "${IDENTITIES[SELF_LOGIN]:-}" ]]; then
    text="${text//${IDENTITIES[SELF_LOGIN]}/\{SELF_LOGIN\}}"
  fi
  printf '%s' "$text"
}

# --- SELF_LOGIN: resolve at runtime, per identity-resolve.sh, and inject it
# into IDENTITIES so the substitution above does the work unchanged.
#
# --list-patterns is the one exception (D4): it must never fill or resolve
# {SELF_LOGIN}, so that stream can never carry a resolved login regardless
# of what this checkout could resolve it to. Every other {TOKEN} keeps
# filling in --list-patterns exactly as before — this repo's own
# engine-side IDENTITIES entries are what build-public-seed.sh's leak check
# depends on seeing filled.
SELF_LOGIN_RESOLVED=""
if [[ "$LIST_ONLY" -eq 0 ]] && SELF_LOGIN_RESOLVED="$(resolve_self_login "$SELF_ROOT")"; then
  IDENTITIES["SELF_LOGIN"]="$SELF_LOGIN_RESOLVED"
fi

# A bare top-level `SELF_LOGIN=undeclared` line, matched the same
# structure-blind way repo-target-gate.sh reads `NO_IDENTITIES=declared` —
# not inside any === ..._START/END === block, so parse_block never sees it.
# Its presence means: "this file's {SELF_LOGIN} is expected to resolve at
# runtime, and failing to resolve here is a legitimate, declared state
# rather than rot." Absence means an unresolved {SELF_LOGIN} is a hard
# failure like any other malformed file.
SELF_LOGIN_DECLARED="$(sed -n 's/^[[:space:]]*SELF_LOGIN=\(.*\)$/\1/p' "$RULES_FILE" | head -1)"
SELF_LOGIN_DECLARED="$(trim "$SELF_LOGIN_DECLARED")"
SELF_LOGIN_DEGRADED=0

# --- FORBIDDEN_PATTERNS (raw + filled, kept index-aligned) ---
RAW_PATTERNS=()
ALL_PATTERNS=()
while IFS= read -r t; do
  filled="$(fill_tokens "$t")"
  # Any {...} left over is a token nothing filled, and would match nothing.
  # Only a regex repeat ({3} {3,} {,3} {3,5}) may stay.
  rest="$filled" unfilled=0
  while [[ "$rest" =~ \{([^{}]*)\}(.*) ]]; do
    inner="${BASH_REMATCH[1]}" rest="${BASH_REMATCH[2]}"
    [[ "$inner" =~ ^([0-9]+(,[0-9]*)?|,[0-9]+)$ ]] || unfilled=1
  done
  if [[ "$unfilled" -eq 1 ]]; then
    if [[ "$t" == "{SELF_LOGIN}" ]]; then
      if [[ "$LIST_ONLY" -eq 1 ]]; then
        # D4: list mode always emits the token literally, resolvable or not.
        RAW_PATTERNS+=("$t")
        ALL_PATTERNS+=("$t")
        continue
      fi
      if [[ "$SELF_LOGIN_DECLARED" == "undeclared" ]]; then
        SELF_LOGIN_DEGRADED=1
        continue
      fi
      echo "FAIL: {SELF_LOGIN} did not resolve, and this rules file does not declare SELF_LOGIN=undeclared — set \"boss_github_username\" in .autonomous-team/config.json, or run: git config fulcrumaxe.selfLogin <your-github-login>"
      HITS=$((HITS + 1))
      continue
    fi
    already_reported=0
    for bad_key in "${!BAD_IDENTITY_KEYS[@]}"; do
      if [[ "$filled" == *"{$bad_key}"* ]]; then
        already_reported=1
        break
      fi
    done
    [[ "$already_reported" -eq 1 ]] && continue
    echo "FAIL: forbidden pattern still contains an unresolved {TOKEN} after substitution — refusing to run it as a regex: $filled"
    HITS=$((HITS + 1))
    continue
  fi
  RAW_PATTERNS+=("$t")
  ALL_PATTERNS+=("$filled")
done < <(parse_block FORBIDDEN_PATTERNS)

if [[ "${#ALL_PATTERNS[@]}" -eq 0 ]]; then
  echo "FAIL: zero forbidden patterns parsed from $RULES_FILE — refusing to report a vacuous PASS"
  exit 1
fi

# --- PREPUSH_EXEMPT ---
# Tab-separated `pattern<TAB>reason`. A line with no tab is a hard failure
# rather than an exemption with no stated reason (the same rule export.sh
# applies to REWRITE lines). A pattern here that is not a
# FORBIDDEN_PATTERNS line verbatim is a hard failure: that coupling is what
# stops an exemption from silently outliving the pattern it exempts.
declare -A EXEMPT_RAW
while IFS= read -r t; do
  if [[ "$t" != *$'\t'* ]]; then
    echo "FAIL: PREPUSH_EXEMPT entry has no tab (need pattern<TAB>reason) — refusing to treat it as an exemption with no stated reason: $t"
    HITS=$((HITS + 1))
    continue
  fi
  ex_pattern="${t%%$'\t'*}"
  ex_reason="$(trim "${t#*$'\t'}")"
  if [[ -z "$ex_pattern" || -z "$ex_reason" ]]; then
    echo "FAIL: malformed PREPUSH_EXEMPT entry (need pattern<TAB>reason, both non-empty): $t"
    HITS=$((HITS + 1))
    continue
  fi
  found=0
  for raw in "${RAW_PATTERNS[@]}"; do
    [[ "$raw" == "$ex_pattern" ]] && { found=1; break; }
  done
  if [[ "$found" -eq 0 ]]; then
    echo "FAIL: PREPUSH_EXEMPT names a pattern that is not in FORBIDDEN_PATTERNS verbatim (stale exemption — the pattern was edited or removed without updating this entry): $ex_pattern"
    HITS=$((HITS + 1))
    continue
  fi
  EXEMPT_RAW["$ex_pattern"]=1
done < <(parse_block PREPUSH_EXEMPT)

# --- PATH_EXEMPT ---
# pattern<TAB>path-prefix<TAB>reason. See the header. Fail closed on every
# malformed or stale line.
PX_FILLED=()
PX_PREFIX=()
while IFS= read -r t; do
  IFS=$'\t' read -r px_pattern px_prefix px_reason px_extra <<<"$t"
  px_reason="$(trim "${px_reason:-}")"
  if [[ -z "${px_pattern:-}" || -z "${px_prefix:-}" || -z "$px_reason" || -n "${px_extra:-}" ]]; then
    echo "FAIL: malformed PATH_EXEMPT entry (need exactly pattern<TAB>path-prefix<TAB>reason, all non-empty): $t"
    HITS=$((HITS + 1))
    continue
  fi
  case "$px_prefix" in
    */) ;;
    *) echo "FAIL: PATH_EXEMPT prefix must end in '/': $px_prefix"; HITS=$((HITS + 1)); continue ;;
  esac
  case "$px_prefix" in
    /*|*..*|*'*'*|*'?'*|*'['*) echo "FAIL: PATH_EXEMPT prefix must be a plain relative directory: $px_prefix"; HITS=$((HITS + 1)); continue ;;
  esac
  px_found=-1
  for i in "${!RAW_PATTERNS[@]}"; do
    [[ "${RAW_PATTERNS[$i]}" == "$px_pattern" ]] && { px_found=$i; break; }
  done
  if [[ "$px_found" -lt 0 ]]; then
    echo "FAIL: PATH_EXEMPT names a pattern that is not in FORBIDDEN_PATTERNS verbatim (stale entry): $px_pattern"
    HITS=$((HITS + 1))
    continue
  fi
  PX_FILLED+=("${ALL_PATTERNS[$px_found]}")
  PX_PREFIX+=("$px_prefix")
done < <(parse_block PATH_EXEMPT)

# Enforced = every forbidden pattern that is not explicitly exempt.
# Default-enforce: a NEW pattern added to FORBIDDEN_PATTERNS is enforced
# here with no registration step.
PATTERNS=()
for i in "${!RAW_PATTERNS[@]}"; do
  [[ -n "${EXEMPT_RAW[${RAW_PATTERNS[$i]}]+x}" ]] && continue
  PATTERNS+=("${ALL_PATTERNS[$i]}")
done

if [[ "$LIST_ONLY" -eq 1 ]]; then
  [[ "$HITS" -gt 0 ]] && exit 1
  if [[ "$LIST_PATH_EXEMPT" -eq 1 ]]; then
    for i in "${!PX_FILLED[@]}"; do printf '%s\t%s\n' "${PX_FILLED[$i]}" "${PX_PREFIX[$i]}"; done
    exit 0
  fi
  printf '%s\n' "${PATTERNS[@]}"
  exit 0
fi

if [[ "${#PATTERNS[@]}" -eq 0 ]]; then
  echo "FAIL: every forbidden pattern is exempt from the pre-push scan — this gate would check nothing, which is worse than not existing"
  exit 1
fi

# A grep that finds nothing would pass everything: it has to find a known word.
if ! printf 'a known word\n' | grep -qaE 'known word' 2>/dev/null; then
  echo "FAIL: grep does not find a word that is there — nothing would be checked"
  exit 1
fi

if [[ -z "$UTF8_LOCALE" ]]; then
  if printf '%s\n' "${ALL_PATTERNS[@]}" | grep -qa $'[\x80-\xff]'; then
    echo "FAIL: no UTF-8 locale works here and the rules hold letters outside ASCII, which would not be matched properly — install one (C.UTF-8 or en_US.UTF-8)"
    exit 1
  fi
  echo "WARNING: no UTF-8 locale works here: letters outside ASCII are matched only byte by byte"
fi

# --- ALLOWLIST ---
# path:anchor:reason, content-anchored (D#2186). The five fail-closed rules
# are preserved from identifier-gate.sh: exactly 2 colons, no purely-numeric
# anchor, path must exist, anchor must match exactly one line, and the
# resolved line must still match a forbidden pattern (stale cover is a
# FAIL, not a silent drop).
#
# One adaptation, stated rather than hidden: identifier-gate.sh proves rule
# 5 as a side effect of its whole-tree scan (an entry never "seen" during
# the scan is stale). This scan is diff-scoped, so an allowlisted line
# normally is not in the diff at all and that coupling would report every
# entry as stale. Rule 5 is therefore checked DIRECTLY against the resolved
# line here. Same rule, checked head-on instead of inferred.
declare -A ALLOWLIST_KEY
ALLOWLIST_COUNT=0
ANCHOR_TMP=()
while IFS= read -r t; do
  [[ "$TEXT_ONLY" -eq 1 ]] && continue
  colon_count="$(grep -o ':' <<<"$t" | wc -l)"
  if [[ "$colon_count" -ne 2 ]]; then
    echo "FAIL: allowlist entry has $colon_count colon(s), need exactly 2 (path:anchor:reason): $t"
    HITS=$((HITS + 1))
    continue
  fi
  path="${t%%:*}"
  rest="${t#*:}"
  anchor="${rest%%:*}"
  reason="${rest#*:}"
  if [[ -z "$path" || -z "$anchor" || -z "$reason" || "$reason" == "$rest" ]]; then
    echo "FAIL: malformed allowlist entry (need path:anchor:reason): $t"
    HITS=$((HITS + 1))
    continue
  fi
  if [[ "$anchor" =~ ^[0-9]+$ ]]; then
    echo "FAIL: allowlist anchor '$anchor' is purely numeric — that is a re-armed line-pin, not a content anchor: $t"
    HITS=$((HITS + 1))
    continue
  fi
  anchor_file="$REPO_ROOT/$path"
  if [[ -n "$COMMIT_SHA" ]]; then
    # A path that is not in the commit cannot be hit by it: skipped, not stale.
    git -C "$GIT_ROOT" cat-file -e "${COMMIT_SHA}:${path}" 2>/dev/null || continue
    anchor_file="$(mktemp)"
    ANCHOR_TMP+=("$anchor_file")
    git -C "$GIT_ROOT" show "${COMMIT_SHA}:${path}" >"$anchor_file" 2>/dev/null
  fi
  if [[ ! -f "$anchor_file" ]]; then
    echo "FAIL: allowlist entry references a path not found in the tree: $path"
    HITS=$((HITS + 1))
    continue
  fi
  mapfile -t anchor_lines < <(grep -nF -- "$anchor" "$anchor_file" 2>/dev/null)
  match_count="${#anchor_lines[@]}"
  if [[ "$match_count" -eq 0 ]]; then
    echo "FAIL: allowlist anchor matches zero lines in $path (stale): $anchor"
    HITS=$((HITS + 1))
    continue
  fi
  if [[ "$match_count" -gt 1 ]]; then
    echo "FAIL: allowlist anchor matches $match_count lines in $path (ambiguous): $anchor"
    HITS=$((HITS + 1))
    continue
  fi
  lineno="${anchor_lines[0]%%:*}"
  resolved_text="${anchor_lines[0]#*:}"
  still_forbidden=0
  for p in "${ALL_PATTERNS[@]}"; do
    if line_matches "$p" "$resolved_text"; then
      still_forbidden=1
      break
    fi
  done
  if [[ "$still_forbidden" -eq 0 ]]; then
    echo "FAIL: stale allowlist entry '$path:$lineno' — the anchored line no longer matches a forbidden pattern"
    HITS=$((HITS + 1))
    continue
  fi
  ALLOWLIST_KEY["$path:$lineno"]=1
  ALLOWLIST_COUNT=$((ALLOWLIST_COUNT + 1))
done < <(parse_block ALLOWLIST)

# --- Resolve the diff base ---
# Same resolution order as preflight-common.sh's get_changed_files: an
# unresolvable base is a hard failure, never an empty diff reported as
# "nothing changed".
#
# The validation below is deliberately OUTSIDE the auto-resolve branch, and
# that placement is the whole point. When it only guarded the auto-resolve
# path, `--base <nonexistent-ref>` sailed past it: `git diff` printed
# nothing to stdout, its error went to /dev/null, and the scan reported
# `PASS ... files=0 added_lines=0` with a real forbidden identifier sitting
# in a tracked file. A gate reporting success having scanned nothing is
# precisely the defect this gate exists to prevent, and it does not stop
# being that defect when it is the gate's own. run_always_gates() passes no
# arguments and so never hit it — but a CI job naturally passes an explicit
# base, which is exactly how the next phase of this work will call it.
if [[ -z "$BASE_REF" && "$TEXT_ONLY" -eq 0 ]]; then
  if git -C "$REPO_ROOT" rev-parse --verify --quiet "origin/main^{commit}" >/dev/null 2>&1; then
    BASE_REF="origin/main"
  elif git -C "$REPO_ROOT" rev-parse --verify --quiet "HEAD~1^{commit}" >/dev/null 2>&1; then
    BASE_REF="HEAD~1"
  else
    echo "FAIL: could not resolve a diff base — neither 'origin/main' nor 'HEAD~1' exists in this checkout. Refusing to report an empty diff as \"no lines added\"; in CI this usually means the checkout needs a deeper fetch."
    exit 1
  fi
fi

if [[ -n "$COMMIT_SHA" ]] && ! git -C "$GIT_ROOT" rev-parse --verify --quiet "${COMMIT_SHA}^{commit}" >/dev/null 2>&1; then
  echo "FAIL: --commit '$COMMIT_SHA' does not resolve to a commit in this checkout. Refusing to report an empty diff as \"no lines added\"."
  exit 1
fi

if [[ "$TEXT_ONLY" -eq 0 ]] && ! git -C "$REPO_ROOT" rev-parse --verify --quiet "${BASE_REF}^{commit}" >/dev/null 2>&1; then
  echo "FAIL: diff base '$BASE_REF' does not resolve to a commit in this checkout. Refusing to report an empty diff as \"no lines added\" — a scan with an unresolvable base reads exactly like a clean tree."
  exit 1
fi

# --- Collect added lines from the diff ---
# `git diff -U0 <base>` compares the WORKING TREE against the base, so an
# identifier that is written but not yet committed is caught too — which is
# the point of a gate an executor runs mid-task, before any push.
#
# --no-renames is deliberate: a rename recorded as a rename shows no added
# content, which would let an archive-shaped move of a file smuggle
# identifiers past the scan under a different path. Excluded paths are
# dropped by rewriting their file header to /dev/null in the filter below,
# so archive/ moves stay out of scope on their destination path, explicitly.
HIT_PATHS=()
HIT_LINES=()
CONTENT_FILE="$(mktemp)"
GREP_OUT="$(mktemp)"
GREP_ERR="$(mktemp)"
cleanup() { rm -f "$CONTENT_FILE" "$GREP_OUT" "$GREP_ERR" "${DIFF_FILE:-}" "${ANCHOR_TMP[@]}"; }
trap cleanup EXIT

# The diff goes to a file so that its exit status is reachable.
DIFF_FILE="$(mktemp)"
DIFF_OPTS=(-c core.quotepath=off diff -U0 --no-color --no-ext-diff --no-renames
  --no-textconv --no-relative --src-prefix=a/ --dst-prefix=b/)
# A commit is read with plumbing, which personal git settings do not reach.
TREE_OPTS=(-c core.quotepath=off diff-tree -r --no-renames --no-relative --no-textconv
  --no-ext-diff --no-color --ignore-submodules=none)
diff_rc=0
if [[ -n "$COMMIT_SHA" ]]; then
  git -C "$GIT_ROOT" "${TREE_OPTS[@]}" -p -U0 --src-prefix=a/ --dst-prefix=b/ "$BASE_REF" "$COMMIT_SHA" >"$DIFF_FILE" 2>"$GREP_ERR" || diff_rc=$?
elif [[ "$TEXT_ONLY" -eq 0 ]]; then
  git -C "$REPO_ROOT" "${DIFF_OPTS[@]}" "$BASE_REF" -- . >"$DIFF_FILE" 2>"$GREP_ERR" || diff_rc=$?
fi
if [[ "$diff_rc" -ne 0 ]]; then
  echo "FAIL: git diff failed — refusing to report an empty diff as \"no lines added\""
  exit 1
fi
if [[ -n "$COMMIT_SHA" ]]; then
  # A binary file has no hunks in a -U0 diff, so it cannot be scanned: refused.
  if ! git -C "$GIT_ROOT" "${TREE_OPTS[@]}" --numstat -z "$BASE_REF" "$COMMIT_SHA" >"$GREP_OUT" 2>"$GREP_ERR"; then
    echo "FAIL: git diff --numstat failed — refusing to report a clean scan"
    exit 1
  fi
  while IFS= read -r -d '' numstat_rec; do
    if [[ "$numstat_rec" == $'-\t-\t'* ]]; then
      echo "FAIL: binary file in the commit cannot be scanned and is refused: ${numstat_rec#$'-\t-\t'}"
      HITS=$((HITS + 1))
      continue
    fi
    numstat_added="${numstat_rec%%$'\t'*}"
    COMMIT_ADDS=$((COMMIT_ADDS + numstat_added))
  done < "$GREP_OUT"
  # git calls a file binary only for an early NUL byte. A later one, as in
  # UTF-16 text, would pass through the line scan unread: refused.
  if ! git -C "$GIT_ROOT" "${TREE_OPTS[@]}" --raw -z --no-abbrev "$BASE_REF" "$COMMIT_SHA" >"$GREP_OUT" 2>"$GREP_ERR"; then
    echo "FAIL: git diff --raw failed — refusing to report a clean scan"
    exit 1
  fi
  while IFS= read -r -d '' raw_meta && IFS= read -r -d '' raw_path; do
    read -r _ raw_mode _ raw_blob _ <<<"$raw_meta"
    # Deletions and submodule pointers have no content here.
    [[ "$raw_blob" == *[!0]* && "$raw_mode" != 160000 ]] || continue
    raw_size="$(git -C "$GIT_ROOT" cat-file -s "$raw_blob")" || { echo "FAIL: cannot read $raw_path in the commit"; exit 1; }
    raw_clean="$(git -C "$GIT_ROOT" cat-file blob "$raw_blob" | tr -d '\000' | wc -c)"
    if [[ "${raw_clean//[[:space:]]/}" != "$raw_size" ]]; then
      echo "FAIL: a NUL byte in a file of the commit (binary or UTF-16) cannot be scanned and is refused: $raw_path"
      HITS=$((HITS + 1))
    fi
  done < "$GREP_OUT"
fi

commit_seen=0
cur_file=""
cur_line=0
in_hunks=0
scanned_files=0
declare -A seen_files
# Files that are not there at the base: PATH_EXEMPT does not cover them.
declare -A new_files
file_is_new=0
while IFS= read -r line; do
  # `in_hunks` disambiguates a file header from content. An ADDED line whose
  # own text starts with "++" arrives as "+++ b/..." and is indistinguishable
  # from a file header by prefix alone. Headers only ever appear before the
  # first @@ of a file, so once hunks have started, "+++" is content.
  case "$line" in
    "diff --git "*)
      cur_file=""
      cur_line=0
      in_hunks=0
      file_is_new=0
      continue
      ;;
  esac
  if [[ "$in_hunks" -eq 0 ]]; then
    case "$line" in
      "new file mode "*)
        file_is_new=1
        continue
        ;;
      '+++ "'*)
        echo "FAIL: a path in the diff is quoted by git (a quote, backslash or control character) and cannot be scanned: refused"
        HITS=$((HITS + 1))
        continue
        ;;
      "+++ b/"*)
        cur_file="${line#+++ b/}"
        [[ "$file_is_new" -eq 0 ]] || new_files["$cur_file"]=1
        if is_excluded_path "$cur_file"; then
          cur_file=""
          continue
        fi
        if [[ -z "${seen_files[$cur_file]+x}" ]]; then
          seen_files["$cur_file"]=1
          scanned_files=$((scanned_files + 1))
        fi
        continue
        ;;
      "+++ /dev/null")
        cur_file=""
        continue
        ;;
    esac
  fi
  case "$line" in
    "@@"*)
      # @@ -a,b +c,d @@ — c is the first new-file line number of the hunk.
      in_hunks=1
      hunk="${line#*+}"
      hunk="${hunk%% *}"
      cur_line="${hunk%%,*}"
      ;;
    "+"*)
      [[ -z "$cur_file" ]] && continue
      HIT_PATHS+=("$cur_file")
      HIT_LINES+=("$cur_line")
      printf '%s\n' "${line:1}" >> "$CONTENT_FILE"
      cur_line=$((cur_line + 1))
      commit_seen=$((commit_seen + 1))
      ;;
  esac
done < "$DIFF_FILE"

# Every line git says the commit adds has to have been read above.
if [[ -n "$COMMIT_SHA" && "$commit_seen" -ne "$COMMIT_ADDS" ]]; then
  echo "FAIL: the commit adds $COMMIT_ADDS line(s) but the scan saw $commit_seen — refusing to report a clean scan"
  HITS=$((HITS + 1))
fi

# Untracked files are absent from `git diff` entirely, so a brand-new file
# carrying a forbidden identifier would read as clean right up until the
# `git add` — which is the worst possible moment for this gate to be
# quiet, since an executor runs preflight while still writing. Every line
# of an untracked file is an added line, so they are scanned whole.
# --exclude-standard honours .gitignore, so build output and node_modules
# stay out. Read-only: no `git add -N`, nothing here touches the index.
while IFS= read -r untracked; do
  [[ -z "$untracked" ]] && continue
  if [[ "$untracked" == '"'* ]]; then
    echo "FAIL: an untracked file's name is quoted by git (a quote, backslash or control character) and cannot be scanned: refused: $untracked"
    HITS=$((HITS + 1))
    continue
  fi
  is_excluded_path "$untracked" && continue
  # -I makes grep report nothing for binary files, so they are skipped.
  [[ -n "$(grep -Ilm1 '' -- "$REPO_ROOT/$untracked" 2>/dev/null)" ]] || continue
  if [[ -z "${seen_files[$untracked]+x}" ]]; then
    seen_files["$untracked"]=1
    scanned_files=$((scanned_files + 1))
  fi
  new_files["$untracked"]=1
  n=0
  while IFS= read -r content || [[ -n "$content" ]]; do
    n=$((n + 1))
    HIT_PATHS+=("$untracked")
    HIT_LINES+=("$n")
    printf '%s\n' "$content" >> "$CONTENT_FILE"
  done < "$REPO_ROOT/$untracked"
done < <(
  # Commit and text mode never read the working tree.
  [[ -n "$COMMIT_SHA" || "$TEXT_ONLY" -eq 1 ]] || git -C "$REPO_ROOT" -c core.quotepath=off ls-files --others --exclude-standard 2>/dev/null
)

for text_spec in "${TEXT_SPECS[@]}"; do
  text_label="${text_spec%%=*}"
  text_file="${text_spec#*=}"
  if [[ ! -f "$text_file" ]]; then
    echo "FAIL: --text file for '$text_label' not found — refusing to report unread text as clean"
    exit 1
  fi
  scanned_files=$((scanned_files + 1))
  n=0
  while IFS= read -r content || [[ -n "$content" ]]; do
    n=$((n + 1))
    HIT_PATHS+=("$text_label")
    HIT_LINES+=("$n")
    printf '%s\n' "$content" >> "$CONTENT_FILE"
  done < "$text_file"
done

ADDED_LINES="${#HIT_PATHS[@]}"
SUMMARY="base=$BASE_REF${COMMIT_SHA:+ commit=${COMMIT_SHA:0:12}} patterns=${#PATTERNS[@]}/${#ALL_PATTERNS[@]} allowlist=$ALLOWLIST_COUNT files=$scanned_files added_lines=$ADDED_LINES"

if [[ "$ADDED_LINES" -gt 0 ]]; then
  for pattern in "${PATTERNS[@]}"; do
    # grep into a file rather than a pipeline so its real exit status is
    # reachable: 0 = matches, 1 = none, 2+ = the pattern itself errored.
    # Swallowing 2+ means a broken pattern checks nothing and nobody can
    # tell (D#1844 security review, warning 4).
    # -a: a line with a broken UTF-8 byte is matched like any other, not
    # reported as "binary file matches" with nothing to read.
    grep_either "$pattern" "$CONTENT_FILE"
    grep_rc=$?
    if [[ "$grep_rc" -eq 0 && ! -s "$GREP_OUT" ]]; then
      echo "FAIL: grep reported a match and printed none, treating as a hard failure: $(redact_self_login "$pattern")"
      HITS=$((HITS + 1))
      continue
    fi
    if [[ "$grep_rc" -ge 2 ]]; then
      echo "FAIL: pattern errored during scan (grep exit $grep_rc), treating as a hard failure rather than a silent skip: $(redact_self_login "$pattern")"
      if [[ -s "$GREP_ERR" ]]; then
        while IFS= read -r errline; do
          echo "       grep stderr: $(redact_self_login "$errline")"
        done < "$GREP_ERR"
      fi
      HITS=$((HITS + 1))
      continue
    fi
    while IFS= read -r out; do
      [[ -z "$out" ]] && continue
      idx="${out%%:*}"
      idx=$((idx - 1))
      hit_path="${HIT_PATHS[$idx]}"
      hit_line="${HIT_LINES[$idx]}"
      if [[ -n "${ALLOWLIST_KEY[$hit_path:$hit_line]+x}" ]]; then
        continue
      fi
      # PATH_EXEMPT: the working-tree scan only, and only for a file that
      # already exists at the base.
      px_skip=0
      if [[ -z "$COMMIT_SHA" && "$TEXT_ONLY" -eq 0 && -z "${new_files[$hit_path]+x}" ]]; then
        for i in "${!PX_FILLED[@]}"; do
          [[ "${PX_FILLED[$i]}" == "$pattern" && "$hit_path" == "${PX_PREFIX[$i]}"* ]] || continue
          px_skip=1
          break
        done
      fi
      [[ "$px_skip" -eq 1 ]] && continue
      echo "FAIL: forbidden identifier added at $hit_path:$hit_line [pattern: $(redact_self_login "$pattern")]"
      HITS=$((HITS + 1))
    done < "$GREP_OUT"
  done
fi

if [[ "$SELF_LOGIN_DEGRADED" -eq 1 ]]; then
  echo "NOTE: {SELF_LOGIN} is not configured for this checkout, so this scan enforces only the patterns that do not depend on it. Set \"boss_github_username\" in .autonomous-team/config.json, or run: git config fulcrumaxe.selfLogin <your-github-login>"
fi

if [[ "$HITS" -gt 0 ]]; then
  echo "FAIL ($SUMMARY)"
  echo "  This is a pre-push guardrail: once development is public, a commit carrying one of these identifiers is world-readable the moment it lands, and force-push does not recall it. Fix the line at source — open-source/IDENTIFIER-RULES.txt's IDENTITIES block names the replacement. An allowlist entry is not the remedy."
  exit 1
fi
echo "PASS ($SUMMARY)"
exit 0
