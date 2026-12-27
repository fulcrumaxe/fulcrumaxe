"""Each command is judged by itself: on a later line, behind a keyword or a
wrapper, and from a python program. A normal day's commands stay allowed."""

import time

import pytest

from hooks import sandbox_rules as rules

S = "scripts/spawn-" + "agent.sh"
M = "bash scripts/merge-and-" + "hook.sh --pr 5"
G = "gh pr " + "merge 5"
POST = "gh api repos/o/r/issues/1 -f state=closed"
REFUSED = [
    "echo $((1<<8))\ngh pr merge 5",
    "n=$((1<<8))\ngh api repos/o/r/issues/1 -f state=closed",
    "B=\"$(pwd)\" # don't\ngh api repos/o/r/issues/1 -f body='b'",
    'git commit -m "x"\n' + G,
    "true\nbash " + S,
    "true\n" + M,
    "if " + G + "; then echo ok; fi",
    "for i in 1; do " + G + "; done",
    "while true; do bash " + S + "; done",
    "{ bash " + S + "; }",
    "! bash " + S,
    "if bash " + S + "; then :; fi",
    "if " + M + "; then :; fi",
    "if " + POST + "; then :; fi",
    "{ " + POST + "; }",
    "! " + POST,
    "/bin/bash " + S,
    "/usr/bin/env bash " + S,
    "/usr/bin/python3 fx_engine/" + "trigger.py",
    "/bin/sh -c 'bash " + S + "'",
    "/bin/bash -c '" + G + "'",
    "python3 -c \"__import__('os').system('bash " + S + "')\"",
    "python3 -c \"import os; os.system('bash " + S + "')\"",
    "python3 -c \"import subprocess; subprocess.run(['bash', '" + S + "'])\"",
    "python3 -c \"import subprocess; subprocess.run(['gh', 'pr', " + "'merge', '5'])\"",
    "python3 -c \"\nimport os\nos.system('" + G + "')\n\"",
    "python3 <<'EOF'\nimport os\nos.system('" + POST + "')\nEOF",
    "bash <<'EOF'\nif true; then " + G + "; fi\nEOF",
    "gh api --jq .x graphql -fquery='mutation { mergePullRequest(input:{}) { x } }'",
    "gh api --jq .x graphql -fquery='mutation { addCollaborator(input:{}) { x } }'",
    "ls | xargs bash " + S,
    "find . -maxdepth 1 -exec bash " + S + " {} \\;",
    "flock /tmp/l bash " + S,
    "flock -w 5 /tmp/l " + M,
    "flock /tmp/l -c 'bash " + S + "'",
    "sudo bash " + S,
    "sudo -u x " + G,
    "xargs " + G,
    "find . -exec " + G + " \\;",
    'B="$(echo "see #5")"; gh api repos/o/r/issues/1 -f body="$B"',
    "echo a\\ #b; " + POST,
]
ALLOWED = [
    "echo $((1<<8))\ngh api repos/o/r/issues/1\nrm -f out.json",
    "(( mask = 1 << 8 ))\ngh api repos/o/r/issues/1 | cut -f1",
    'git commit -m "x"\ngit push',
    'git commit -m "Say why ' + G + ' is refused\n\n' + G + ' stays with the lead; so does ' + M + '"',
    "git commit -F - <<'EOF'\nA note\n\n" + G + "\nif " + POST + "; then :; fi\nbash " + S + "\nEOF",
    "git commit -m \"$(cat <<'EOF'\nsay \"hi\"\n" + G + " is refused (see #5)\n{ bash " + S + "; }\nEOF\n)\"",
    "cat > note.md <<EOF\nrun `echo`\n" + G + "\nEOF\ngit add note.md",
    "gh pr comment 5 --body 'we never " + G + " here; " + POST + "'",
    "if grep -q '" + G + "' CLAUDE.md; then echo yes; fi",
    "for f in scripts/*.sh; do bash -n \"$f\"; done",
    "if bash -n " + S + "; then echo ok; fi",
    "{ cat " + S + "; grep -n x " + S + "; }",
    "find . -name '*.sh' | xargs grep -n spawn-" + "agent.sh",
    "find scripts -name '*.sh' -exec grep -l spawn-" + "agent.sh {} +",
    "sudo -n true\nflock /tmp/l echo done",
    "gh api repos/o/r/pulls/5 --jq .head.sha\nrm -f old.txt",
    "gh api graphql -f query='query { viewer { login } }'\ngit status",
    "gh api graphql -f query='mutation($t:ID!){ addLabelsToLabelable(input:{labelableId:$t, labelIds:[\"L\"]}) { clientMutationId } }' -f t=PR_abc123",
    "if true; then gh api graphql -f query='\n  mutation($id: ID!, $l: [ID!]!) {\n    removeLabelsFromLabelable(input: {labelableId: $id, labelIds: $l}) { clientMutationId }\n  }' -f id=PR_abc123 -F l='[\"a\"]'; fi",
    "gh api graphql -f query='query($o:String!){ repository(owner:$o, name:\"r\") { pullRequest(number:5) { id } } }' -f o=me\nrm -f x",
    "git log --oneline | head -5\n# then " + G + " by the lead\ngit status",
]

CWD = "/x/.claude/worktrees/agent-1"


def refusal(command):
    spawn = rules.check_claude_spawn([], command)
    other = rules.classify_bash(command, CWD)
    return "" if spawn.allow and other.allow else (spawn.reason or other.reason)


@pytest.mark.parametrize("command", REFUSED)
def test_refused(command):
    assert refusal(command)


@pytest.mark.parametrize("command", ALLOWED)
def test_allowed(command):
    assert refusal(command) == ""


@pytest.mark.parametrize("before", [
    "find . " + "-exec find . " * 30,
    "find . " + "-exec find . " * 3000,
    "env " * 900 + "true",
    "flock /tmp/l " * 900 + "true",
    "echo a" + "\n" * 60000,
])
def test_repetitive_text_is_answered_in_time(before):
    command = before + "\ngit reset --hard"
    started = time.monotonic()
    assert rules._refused_in_one_command(command) is None
    assert refusal(command)
    assert time.monotonic() - started < 1


def test_past_the_budget_the_added_step_gives_no_opinion():
    assert rules._refused_in_one_command("echo a\n" * 60000 + G) is None
    assert rules._refused_in_one_command("echo a\n" * 100 + G)
