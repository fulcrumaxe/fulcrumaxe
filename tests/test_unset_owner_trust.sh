#!/usr/bin/env bash
# tests/test_unset_owner_trust.sh -- between the install and the interview the
# owner login is not set. That must trust nobody extra, not everybody.
#
# Run: bash tests/test_unset_owner_trust.sh
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK" AUTONOMOUS_TEAM_STATE_DIR="$WORK/state" PYTHONDONTWRITEBYTECODE=1

python3 - "$SRC" "$WORK" <<'PY'
import sys
from pathlib import Path

src, work = sys.argv[1], Path(sys.argv[2])
sys.path[:0] = [src + "/scripts/lib", src]
import external_intake_gate as gate
import pr_comment_trust as comments

gate._bot_account = lambda: "example-bot"
failed = 0


def check(name, ok):
    global failed
    failed += not ok
    print(f"  {'PASS' if ok else 'FAIL'}: {name}")


for label, config in (("no key", {}), ("empty", {"boss_github_username": ""}), ("null", {"boss_github_username": None})):
    allowed = gate.resolve_allowlist(config, cache_path=work / f"c-{label[:2]}.json",
                                     collaborators_fetcher=lambda *_: set(), force_refresh=True)
    check(f"owner {label}: only the bot is trusted", allowed == {"example-bot"})
    for author in ("a-stranger", "", None):
        check(f"owner {label}: author {author!r} is not trusted",
              not comments.is_trusted_author(author, allowed)
              and gate.classify_provenance(author, allowed) == "external")
sys.exit(1 if failed else 0)
PY
