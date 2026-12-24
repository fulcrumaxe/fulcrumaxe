#!/usr/bin/env bash
# The "only the owner's merge is left" comment: not on a held pull request, and
# the owner's login from config.json is never run as shell.
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/p/.autonomous-team"
# Labels of pull request N come from the file labels-N; no file means gh fails.
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") cat "$WORK/labels-$3" ;;
  "pr comment") printf '%s|' "$@" >> "$WORK/comments"; echo >> "$WORK/comments" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/gh"
export WORK PATH="$WORK/bin:$PATH"
# shellcheck source=scripts/lib/owner-wait-comment.sh
source "$SRC/scripts/lib/owner-wait-comment.sh"

PASS=0; FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1 -- $2"; FAIL=$((FAIL + 1)); }
config() { printf '%s' "$1" > "$WORK/p/.autonomous-team/config.json"; }
post() { rm -f "$WORK/comments"; post_owner_wait_comments acme/widget "$WORK/p/.autonomous-team/config.json" false "$@" 2>&1; }

config '{"boss_github_username": "example-owner"}'
printf 'code-review-passed\n' > "$WORK/labels-1"
post "1:a title" >/dev/null
grep -q 'pr|comment|1|.*Waiting for @example-owner to merge' "$WORK/comments" \
  && ok "a passed pull request is told who merges" || bad "comment" "$(cat "$WORK/comments" 2>/dev/null)"

n=2
for label in "${MERGE_GATE_NACK_LABELS[@]}"; do
  printf 'code-review-passed\n%s\n' "$label" > "$WORK/labels-$n"
  out="$(post "$n:held")"
  if [ ! -e "$WORK/comments" ] && grep -q "labelled $label" <<<"$out"; then ok "no comment with $label"
  else bad "$label" "$out"; fi
  n=$((n + 1))
done

out="$(post "99:unreadable")"
[ ! -e "$WORK/comments" ] && ok "no comment when the labels cannot be read" || bad "unreadable" "$out"

config "{\"boss_github_username\": \"x'; touch $WORK/ran; '\"}"
post "1:a title" >/dev/null
[ ! -e "$WORK/ran" ] && grep -q 'Waiting for the project owner to merge' "$WORK/comments" \
  && ok "a login that is not a login is neither run nor posted" || bad "login" "$(cat "$WORK/comments" 2>/dev/null)"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
