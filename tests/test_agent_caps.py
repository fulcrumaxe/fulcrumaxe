"""A new install has one place for how many agents run at once, and every reader agrees."""
import json
import re
import subprocess
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parent.parent
KEYS = {"concurrency_cap_total": 6, "concurrency_cap_executors": 3}


def read(path):
    return (ENGINE / path).read_text(encoding="utf-8")


def test_the_installed_config_names_the_numbers_and_no_others():
    policies = json.loads(read("loop-bootstrap/templates/control-plane-defaults.json.template"))["policies"]
    assert policies["team_lead"] == KEYS
    assert not [role for role, policy in policies.items() if "max_concurrent" in policy]


def test_the_protocol_states_them_and_names_the_setting():
    said = " ".join(read("loop-bootstrap/team-lead-protocol.md").split())
    total, executors = KEYS.values()
    assert f"At most {total} agents at once, {executors} of them executors." in said
    for key in KEYS:
        assert key in said


def test_both_gates_read_that_setting():
    assert "policies.team_lead.concurrency_cap_total" in read("scripts/pre-spawn-check.sh")
    for key in KEYS:
        assert re.search(rf"get policies\.team_lead\.{key}\b", read("scripts/spawn-agent.sh"))


def test_the_install_writes_no_second_number():
    assert '"concurrency_cap"' not in read("scripts/coldstart-project.sh")


@pytest.mark.parametrize("configured, expected", [
    (("", ""), "4 8"), (("null", "null"), "4 8"), (("2", "5"), "2 5"), (("three", "-1"), "3 6"),
])
def test_unset_keeps_the_old_limits_and_a_mistyped_one_gets_the_new(configured, expected):
    lines = read("scripts/spawn-agent.sh").splitlines()
    defaults = [line for line in lines if re.match(r"\s*\[\[ .*\|\| _CAP_(EXECUTORS|TOTAL)=\d+$", line)]
    assert len(defaults) == 4
    script = "\n".join([f"_CAP_EXECUTORS='{configured[0]}'", f"_CAP_TOTAL='{configured[1]}'",
                        *defaults, 'echo "$_CAP_EXECUTORS $_CAP_TOTAL"'])
    done = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=True)
    assert done.stdout.strip() == expected
    assert "|| _TOTAL_CAP=6" in read("scripts/pre-spawn-check.sh")
