#!/usr/bin/env bash
# tests/test_idea_to_executor.sh — the whole path on a freshly installed project, with
# nothing edited by hand: an agent writes an idea, the Team Lead publishes it, an executor
# is refused, the person says yes, `ready`, and the executor starts and gets its prompt.
# Once with one repository and once with two.
#
# The scripts that run are the installed ones. gh is a stand-in that keeps the one
# Discussion in a file; `claude` fails the run if anything starts it. No network.
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/eng" "$T/tmp"
unset ${!AUTONOMOUS_@} ${!FX_@} ${!XDG_@} ${!COLDSTART_@} ${!SPAWN_AGENT_@} CLAUDE_CONFIG_DIR \
  CLAUDE_PROJECT_DIR ROUTE_VIA_DISPATCHER GH_TOKEN GITHUB_TOKEN \
  GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
export TMPDIR="$T/tmp" CLAUDE_BIN=/bin/false PATH="$T/bin:$PATH" PYTHONDONTWRITEBYTECODE=1
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1 GIT_ALLOW_PROTOCOL=ssh:file
export GIT_CONFIG_NOSYSTEM=1 GIT_SSH_COMMAND="$T/bin/ssh-stub" GIT_SSH_VARIANT=simple
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.invalid
export GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.invalid

cat >"$T/bin/gh" <<'STUB'
#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
line = " ".join(args)
state_file = os.environ["GH_STATE"]
with open(state_file + ".log", "a") as log:
    log.write(line.replace("\n", " ")[:300] + "\n")
try:
    state = json.load(open(state_file))
except (OSError, ValueError):
    state = {}


def save():
    with open(state_file, "w") as out:
        json.dump(state, out)


def answer(value, raw=False):
    print(value if raw else json.dumps(value))
    sys.exit(0)


jq = args[args.index("--jq") + 1] if "--jq" in args else ""
if args[:2] == ["auth", "status"]:
    answer("Logged in to github.com account example-bot", raw=True)
if args[:2] == ["auth", "token"]:
    answer("faketoken", raw=True)
if args[:2] == ["api", "user"]:
    if "node_id" in jq:
        answer("example-bot\tU_bot", raw=True)
    answer("example-bot" if jq else {"login": "example-bot", "node_id": "U_bot"}, raw=bool(jq))
if args[:1] == ["label"]:
    sys.exit(0)
if args[:2] in (["issue", "list"], ["pr", "list"]):
    answer([])
if args[:2] == ["repo", "view"]:
    answer("main", raw=True)
if len(args) > 1 and args[0] == "api" and args[1].startswith("repos/"):
    if "/collaborators" in args[1]:
        answer([{"login": "example-bot", "node_id": "U_bot", "permissions": {"push": True}}])
    if jq == ".permissions.push":
        answer("true", raw=True)
    if jq == ".full_name":
        answer(args[1][len("repos/"):], raw=True)
if args[:2] == ["api", "graphql"]:
    values = dict(args[i + 1].split("=", 1) for i, a in enumerate(args[:-1]) if a in ("-f", "-F"))
    query = values.get("query", "")
    if "createDiscussion" in query:
        state.update(title=values["title"], body=values["body"], comments=[])
        save()
        answer({"data": {"createDiscussion": {"discussion": {"number": 1, "url": "https://example.invalid/1"}}}})
    if "addDiscussionComment" in query:
        state["comments"].append(values["body"])
        save()
        answer({"data": {"addDiscussionComment": {"comment": {"url": "https://example.invalid/c"}}}})
    if "updateDiscussion" in query:
        state["body"] = values["body"]
        save()
        answer({"data": {"updateDiscussion": {"discussion": {"url": "https://example.invalid/1"}}}})
    if "discussionCategories" in query:
        answer({"data": {"repository": {"id": "R_1",
                "discussionCategories": {"nodes": [{"id": "C_1", "name": "Ideas"}]},
                "discussions": {"nodes": []}}}})
    if "discussion(number" in query:
        # Only the plans repository holds Discussions.
        named = values.get("owner", "") + "/" + values.get("name", "")
        if named != "acme/plans" and not ('owner:"acme"' in query and 'name:"plans"' in query):
            sys.stderr.write("gh stand-in: a Discussion was asked for outside the plans repository\n")
            sys.exit(1)
        author = state.get("author", "example-bot")
        found = None
        if "body" in state:
            found = {
                "id": "D_1", "number": 1, "url": "https://example.invalid/1",
                "title": state["title"], "body": state["body"], "updatedAt": "2026-01-01T00:00:00Z",
                "author": {"__typename": "User", "login": author,
                           "id": "U_bot" if author == "example-bot" else "U_outsider"},
                "labels": {"nodes": []}, "lastEditedAt": None, "editor": None,
                "userContentEdits": {"totalCount": 0, "nodes": []},
                "comments": {"nodes": [{"body": c} for c in state["comments"]],
                             "pageInfo": {"hasNextPage": False, "endCursor": None}},
            }
        if jq == ".data.repository.discussion":
            answer(found)
        answer({"data": {"repository": {"discussion": found}}})
    if "user(login" in query:
        answer({"data": {"user": {"id": "U_bot", "createdAt": "2020-01-01T00:00:00Z"}}})
    answer({"data": {"repository": {"hasDiscussionsEnabled": True,
            "discussions": {"nodes": [], "pageInfo": {"hasNextPage": False, "endCursor": None}}}}})
sys.stderr.write("gh stand-in: unhandled: " + line[:200] + "\n")
sys.exit(1)
STUB
printf '#!/bin/sh\n[ "$1" = mcp ] || echo "claude $*" >>"%s/claude-calls"\nexit 97\n' "$T" >"$T/bin/claude"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/ps"
printf '#!/bin/sh\nexit 0\n' >"$T/bin/ss"
printf '#!/bin/sh\nexit 7\n' >"$T/bin/curl"
for name in pkill pgrep systemctl crontab tmux; do printf '#!/bin/sh\nexit 1\n' >"$T/bin/$name"; done
# GitHub's ssh addresses are served by local bare repositories, so git still shows the
# real address: a rewritten URL would be read as the repository's name.
cat >"$T/bin/ssh-stub" <<'STUB'
#!/usr/bin/env bash
cmd="${!#}"
path="${cmd#* }"
path="${path//\'/}"
exec "${cmd%% *}" "$SSH_REPOS/${path##*/}"
STUB
chmod +x "$T/bin/"*

# The engine as a checkout someone installs from.
for d in .claude scripts loop-bootstrap fx_engine hooks agents commands open-source engine schemas templates; do
  [[ -e "$SRC/$d" ]] && cp -r "$SRC/$d" "$T/eng/$d"
done
cp "$SRC/requirements.txt" "$T/eng/" 2>/dev/null || true
mkdir -p "$T/eng/.venv/bin" && ln -s "$(command -v python3)" "$T/eng/.venv/bin/python3"

PASS=0
FAIL=0
OUT="" RC=0 D="" P=""
ok() { PASS=$((PASS + 1)); echo "  PASS: $1"; }
no() { FAIL=$((FAIL + 1)); echo "  FAIL: $1 (rc=$RC)"; printf '%s\n' "$OUT" | tail -n 12; }
run() { OUT="$(cd "$P" && timeout 120 "$@" 2>&1 </dev/null)"; RC=$?; }
says() { [[ "$OUT" == *"$1"* ]]; }

new_project() { # name
  D="$T/$1" P="$T/$1/repo"
  mkdir -p "$P" "$D/root" "$D/home"
  export HOME="$D/home" GH_STATE="$D/gh.json" GH_CONFIG_DIR="$D/ghcfg" COLDSTART_STATE_ROOT="$D/root"
  export SSH_REPOS="$D"
  git -C "$D" init -q --bare code.git
  git -C "$D" init -q --bare plans.git
  git -C "$P" init -q -b main
  git -C "$P" commit -q --allow-empty -m base
  git -C "$P" remote add origin git@github.com:acme/plans.git
  git -C "$P" push -q origin HEAD:refs/heads/main
  local tree
  tree="$(printf '100644 blob %s\tapp.txt\n' "$(echo app | git -C "$P" hash-object -w --stdin)" | git -C "$P" mktree)"
  git -C "$P" push -q "$D/code.git" "$(git -C "$P" commit-tree "$tree" -p HEAD -m app):refs/heads/main"
}

walk() { # name, extra install options...
  local name="$1" E idea wt f ready_cmd spawn_cmd
  shift
  echo "--- $name ---"
  new_project "$name"
  OUT="$(timeout 600 bash "$T/eng/scripts/coldstart-unified.sh" --repo acme/plans --path "$P" \
    --name "$name" --mode existing "$@" 2>&1 </dev/null)"
  RC=$?
  E="$P/.fulcrumaxe/engine"
  # The documented command has to finish, and leave the state folder recorded.
  if [[ $RC -eq 0 && -f "$E/scripts/spawn-agent.sh" ]] && grep -q '"state_dir"' "$P/.autonomous-team/project.json"; then
    ok "$name: the documented install finishes"
  else
    OUT="$(tail -n 40 <<<"$OUT")"
    no "$name: the documented install finishes"
    return
  fi
  if [[ $# -gt 0 ]]; then
    if [[ "$(git -C "$D/plans.git" show main:app.txt 2>/dev/null)" == app ]]; then
      ok "$name: the install copied the code into the plans repository"
    else
      no "$name: the install copied the code into the plans repository"
    fi
  fi
  # The install's own dependency step is another test's business.
  mkdir -p "$E/.venv/bin" && ln -sfn "$(command -v python3)" "$E/.venv/bin/python3"
  if grep -q '"bot_account": "example-bot"' "$P/.autonomous-team/config.json"; then
    ok "$name: the install wrote bot_account"
  else
    no "$name: the install wrote bot_account"
  fi

  # The two commands, exactly as the installed instructions give them.
  ready_cmd='python3 .fulcrumaxe/engine/scripts/publish-discussions.py ready <N>'
  spawn_cmd='bash .fulcrumaxe/engine/scripts/spawn-agent.sh --role executor --discussion <N> --task-prompt "<what to build>"'
  for f in CLAUDE.md .fulcrumaxe/engine/PROTOCOL.md .claude/commands/fx-start-the-day.md; do
    if grep -qF -- "$ready_cmd" "$P/$f" && grep -qF -- "$spawn_cmd" "$P/$f"; then
      ok "$name: $f gives both commands in full"
    else
      no "$name: $f gives both commands in full"
    fi
  done
  ready_cmd="${ready_cmd/<N>/1}"
  spawn_cmd="${spawn_cmd/<N>/1}"
  spawn_cmd="${spawn_cmd/<what to build>/the-task-text}"

  git -C "$P" add -A && git -C "$P" commit -q -m "install the engine"
  wt="$P/.claude/worktrees/agent-pm"
  git -C "$P" worktree add -q --detach "$wt" HEAD
  idea="$wt/.discussion-outbox/new/hello"
  mkdir -p "$idea"
  echo "Say hello" >"$idea/title"
  echo "Ideas" >"$idea/category"
  printf '<!-- STATUS:SPEC_READY SINCE:2026-01-01T00:00:00Z -->\n\n## Spec\nplanned_prs: 1\n' >"$idea/body.md"

  run python3 "$E/scripts/publish-discussions.py" publish "$idea"
  if [[ $RC -eq 0 ]] && says "Published D#1"; then ok "$name: the idea is published"; else no "$name: the idea is published"; fi

  run bash -c "$spawn_cmd"
  if [[ $RC -ne 0 ]] && says "it is DISCUSSING" && says "publish-discussions.py ready 1" && ! says the-task-text; then
    ok "$name: before the yes the executor is refused and told the next step"
  else
    no "$name: before the yes the executor is refused and told the next step"
  fi

  run bash -c "$ready_cmd"
  if [[ $RC -eq 0 ]] && says "D#1 is SPEC_READY"; then ok "$name: marked ready"; else no "$name: marked ready"; fi

  run bash -c "$spawn_cmd"
  if [[ $RC -eq 0 ]] && says the-task-text; then
    ok "$name: the executor starts and gets its prompt"
  else
    no "$name: the executor starts and gets its prompt"
    tail -n 15 "$GH_STATE.log"
  fi

  # An install without the key: the refusal says what is wrong, and its command fixes it.
  cp "$P/.autonomous-team/config.json" "$D/config.saved"
  python3 -I -c 'import json,sys; p=sys.argv[1]; c=json.load(open(p)); c.pop("bot_account",None); c.pop("bot_account_id",None); json.dump(c,open(p,"w"),indent=2)' \
    "$P/.autonomous-team/config.json"
  run bash -c "$spawn_cmd"
  if [[ $RC -ne 0 ]] && says 'no "bot_account"' && ! says "must apply the intake-approved label"; then
    ok "$name: a missing bot_account is named, not shown as a missing label"
  else
    no "$name: a missing bot_account is named, not shown as a missing label"
  fi
  local fix
  fix="$(sed -n 's/.*run this in the project folder: //p' <<<"$OUT" | head -n 1)"
  run bash -c "$fix"
  if [[ -n "$fix" && $RC -eq 0 ]]; then run bash -c "$spawn_cmd"; else RC=1; fi
  if [[ $RC -eq 0 ]] && says the-task-text; then
    ok "$name: the printed command puts it right"
  else
    no "$name: the printed command puts it right"
  fi
  cp "$D/config.saved" "$P/.autonomous-team/config.json"

  # An outsider's Discussion stays shut, ready or not.
  python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["author"]="someone-else"; json.dump(s,open(p,"w"))' "$GH_STATE"
  run bash -c "$spawn_cmd"
  if [[ $RC -ne 0 ]] && says "intake-approved" && ! says the-task-text; then
    ok "$name: an outsider's Discussion is still refused"
  else
    no "$name: an outsider's Discussion is still refused"
  fi
}

walk one-repo
walk two-repos --code-repo acme/code --code-default-branch main

if [[ -e "$T/claude-calls" ]]; then
  FAIL=$((FAIL + 1))
  echo "  FAIL: something started claude"
fi
echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
