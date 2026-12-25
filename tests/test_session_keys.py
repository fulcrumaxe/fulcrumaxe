"""The start-of-day warning about keys in the session, and the installed command names."""

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "lib" / "session_keys.py"
REPORT = ROOT / "scripts" / "lib" / "morning_report.py"
sys.path.insert(0, str(ROOT))


def warn(tmp_path, **env):
    done = subprocess.run([sys.executable, "-I", str(SCRIPT), str(tmp_path / "warned")],
                          capture_output=True, text=True, timeout=60, env=env)
    assert done.returncode == 0
    return done.stdout


def test_keys_are_named_never_shown_and_only_once_a_day(tmp_path):
    out = warn(tmp_path, STRIPE_SECRET_KEY="sk-value-one", DATABASE_URL="postgres://u:value-two@host/db")
    assert "DATABASE_URL, STRIPE_SECRET_KEY" in out
    assert "env -u DATABASE_URL -u STRIPE_SECRET_KEY claude" in out
    assert "value-one" not in out and "value-two" not in out
    assert warn(tmp_path, STRIPE_SECRET_KEY="sk-value-one") == ""


def test_passwords_key_names_and_connection_addresses_count(tmp_path):
    out = warn(tmp_path, PGPASSWORD="12345", SSH_PRIVATE_KEY="abc", S3_ACCESS_KEY="abc",
               POSTGRES_URL="postgres://u:p@host/db", APP_DATABASE_URL="postgres://u:p@host/db")
    assert "for example: APP_DATABASE_URL, PGPASSWORD, POSTGRES_URL, S3_ACCESS_KEY, SSH_PRIVATE_KEY\n" in out


def test_the_claude_key_is_said_but_never_unset(tmp_path):
    out = warn(tmp_path, ANTHROPIC_API_KEY="abc", A_TOKEN="abc")
    assert "env -u A_TOKEN claude" in out and "-u ANTHROPIC_API_KEY" not in out
    assert "ANTHROPIC_API_KEY is set" in out
    (tmp_path / "warned").unlink()
    assert "Run:" not in warn(tmp_path, ANTHROPIC_API_KEY="abc")


def test_the_claude_auth_token_is_treated_like_the_key(tmp_path):
    out = warn(tmp_path, ANTHROPIC_AUTH_TOKEN="abc", A_TOKEN="abc")
    assert "env -u A_TOKEN claude" in out and "-u ANTHROPIC_AUTH_TOKEN" not in out
    assert "ANTHROPIC_AUTH_TOKEN is set" in out


def test_the_protocol_rename_needs_no_gnu_sed():
    lines = (ROOT / "loop-bootstrap" / "bootstrap.sh").read_text(encoding="utf-8").splitlines()
    rules = [line.split("'")[1] for line in lines if line.strip().startswith("-e 's#`/")]
    assert len(rules) == 3
    args = [part for rule in rules for part in ("-e", rule)]
    done = subprocess.run(["sed", "--posix", *args], input="`/start-the-day` `/coldstart` `/update`\n",
                          capture_output=True, text=True, timeout=60)
    assert done.stdout == "`/fx-start-the-day` `/fx-coldstart` `/fx-update`\n"


def test_nothing_is_said_about_variables_that_hold_no_secret(tmp_path):
    assert warn(tmp_path, GH_TOKEN="x", CLAUDE_CODE_OAUTH_TOKEN="x", EMPTY_API_KEY="", USE_TOKEN="true",
                MAX_TOKEN="4096", KEY_FILE_SECRET=str(tmp_path),
                DATABASE_URL="postgres:///local", SITE_URL="https://example.com/a",
                NO_PASSWORD="false", HOME=str(tmp_path)) == ""
    assert not (tmp_path / "warned").exists()


def test_the_short_report_shows_the_warning_and_the_command(tmp_path):
    log = tmp_path / "day.log"
    log.write_text("Team Lead — Start the Day\n" + warn(tmp_path, A_API_KEY="abc"), encoding="utf-8")
    out = subprocess.run([sys.executable, str(REPORT), str(log)], capture_output=True, text=True, timeout=60).stdout
    assert "[WARN] Agents in this session can read keys, for example: A_API_KEY" in out
    assert "Run: env -u A_API_KEY claude" in out


def test_installed_text_names_the_fx_commands():
    from fx_engine.engine_text import installed_paths

    text = "Run `/update`, then /start-the-day. See docs/update and `GET /api/coldstart`."
    want = "Run `/fx-update`, then /fx-start-the-day. See docs/update and `GET /api/coldstart`."
    assert installed_paths(text, str(ROOT), ".fulcrumaxe/engine") == want
    assert installed_paths(want, str(ROOT), ".fulcrumaxe/engine") == want
