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
FORBIDDEN_BODY = '{"message":"Resource not accessible by integration","status":"403"}'


def _fragment() -> str:
    src = BOOTSTRAP.read_text()
    m = re.search(r'(  BOT_ACCOUNT_LOGIN="".*?BOT_ACCOUNT_PY\n  else\n.*?\n  fi\n)', src, re.S)
    assert m, "step 16b not found in bootstrap.sh"
    return m.group(1)


def _run(tmp_path, cfg, forbidden=False, recorded=None):
    if not shutil.which("jq"):
        pytest.skip("jq not installed")
    tmp_path.mkdir(parents=True, exist_ok=True)
    bindir = tmp_path / "bin"
    bindir.mkdir()
    rec = tmp_path / "user.json"
    rec.write_text(json.dumps(recorded or RECORDED))
    log = tmp_path / "calls.log"
    if forbidden:
        # A failed `gh api` prints the error JSON on STDOUT and exits 1.
        api = f"echo '{FORBIDDEN_BODY}'\nexit 1\n"
    else:
        api = f'[ "$1 $2" = "api user" ] && exec jq -r "$4" {rec}\nexit 1\n'
    gh = bindir / "gh"
    gh.write_text(
        "#!/usr/bin/env bash\n"
        f'echo "$*" >> {log}\n'
        '[ "$1" = auth ] && exit 0\n' + api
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
    return json.loads(cfgpath.read_text()), api_calls, r


def test_writes_login_and_node_id_from_one_request(tmp_path):
    cfg, api_calls, _ = _run(tmp_path, {"repo": "x"})
    assert cfg["bot_account"] == "acme-automation"
    assert cfg["bot_account_id"] == "MDQ6VXNlcjQy"
    assert len(api_calls) == 1


def test_existing_pin_is_not_overwritten(tmp_path):
    cfg, _, _ = _run(tmp_path, {"bot_account_id": "BOT_keep"})
    assert cfg["bot_account"] == "acme-automation"
    assert cfg["bot_account_id"] == "BOT_keep"


def test_existing_bot_account_leaves_config_alone(tmp_path):
    cfg, _, _ = _run(tmp_path, {"bot_account": "mine"})
    assert cfg == {"bot_account": "mine"}


def test_failed_api_call_with_error_json_on_stdout_writes_nothing(tmp_path):
    cfg, api_calls, r = _run(tmp_path, {"repo": "x"}, forbidden=True)
    assert cfg == {"repo": "x"}
    assert len(api_calls) == 1
    assert "bot_account NOT written" in r.stderr


def test_malformed_login_writes_nothing(tmp_path):
    cfg, _, r = _run(tmp_path, {"repo": "x"}, recorded={**RECORDED, "login": "bad login!"})
    assert cfg == {"repo": "x"}
    assert "bot_account NOT written" in r.stderr


def test_malformed_node_id_writes_nothing(tmp_path):
    cfg, _, _ = _run(tmp_path, {"repo": "x"}, recorded={**RECORDED, "node_id": "x y"})
    assert cfg == {"repo": "x"}


def test_bot_suffix_login_is_accepted(tmp_path):
    cfg, _, _ = _run(tmp_path, {}, recorded={**RECORDED, "login": "my-app[bot]", "node_id": "BOT_kgDOabc"})
    assert cfg["bot_account"] == "my-app[bot]"
    assert cfg["bot_account_id"] == "BOT_kgDOabc"
