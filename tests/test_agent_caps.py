"""A new install has one place for how many agents run at once, and every reader agrees."""
import json
import re
from pathlib import Path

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


def test_a_mistyped_limit_falls_back_to_the_default():
    gate = read("scripts/spawn-agent.sh")
    total, executors = KEYS.values()
    assert f"|| _CAP_TOTAL={total}\n" in gate and f"|| _CAP_EXECUTORS={executors}\n" in gate
    assert f"|| _TOTAL_CAP={total}" in read("scripts/pre-spawn-check.sh")
