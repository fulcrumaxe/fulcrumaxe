"""bootstrap.sh step 16b pins bot_account_id from the same `gh api user` call."""
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

BOOTSTRAP = Path(__file__).resolve().parents[2] / "loop-bootstrap" / "bootstrap.sh"
RECORDED = {"login": "acme-automation", "id": 42, "node_id": "MDQ6VXNlcjQy", "type": "User"}


def _fragment() -> str:
    src = BOOTSTRAP.read_text()
    m = re.search(r'(  BOT_ACCOUNT_LOGIN="".*?BOT_ACCOUNT_PY\n)', src, re.S)
    assert m, "step 16b not found in bootstrap.sh"
    return m.group(1) + "  fi\n"


def _run(tmp_path, cfg):
    if not shutil.which("jq"):
        pytest.skip("jq not installed")
    bindir = tmp_path / "bin"
    bindir.mkdir()
    rec = tmp_path / "user.json"
    rec.write_text(json.dumps(RECORDED))
    log = tmp_path / "calls.log"
    gh = bindir / "gh"
    gh.write_text(
        "#!/usr/bin/env bash\n"
        f'echo "$*" >> {log}\n'
        '[ "$1" = auth ] && exit 0\n'
        f'[ "$1 $2" = "api user" ] && exec jq -r "$4" {rec}\n'
        "exit 1\n"
    )
    gh.chmod(0o755)
    cfgpath = tmp_path / "config.json"
    cfgpath.write_text(json.dumps(cfg))
    script = f"CP_DEFAULTS_DST={cfgpath}\n" + _fragment()
    r = subprocess.run(
        ["bash", "-c", script],
        env={**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}"},
        capture_output=True, text=True,
    )
    assert r.returncode == 0, r.stderr
    api_calls = [c for c in log.read_text().splitlines() if c.startswith("api")]
    return json.loads(cfgpath.read_text()), api_calls


def test_writes_login_and_node_id_from_one_request(tmp_path):
    cfg, api_calls = _run(tmp_path, {"repo": "x"})
    assert cfg["bot_account"] == "acme-automation"
    assert cfg["bot_account_id"] == "MDQ6VXNlcjQy"
    assert len(api_calls) == 1


def test_existing_pin_is_not_overwritten(tmp_path):
    cfg, _ = _run(tmp_path, {"bot_account_id": "BOT_keep"})
    assert cfg["bot_account"] == "acme-automation"
    assert cfg["bot_account_id"] == "BOT_keep"


def test_existing_bot_account_leaves_config_alone(tmp_path):
    cfg, _ = _run(tmp_path, {"bot_account": "mine"})
    assert cfg == {"bot_account": "mine"}
