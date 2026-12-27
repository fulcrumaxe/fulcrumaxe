"""The full-suite run's verdict, and the line about it at the start of the day."""

import importlib.util
import json
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(path):
    spec = importlib.util.spec_from_file_location(Path(path).stem, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


verdict = load("scripts/full_suite_verdict.py")
day = load("scripts/lib/full_suite_line.py")


def junit(path, passed, failed=()):
    cases = [f'<testcase classname="t" name="ok{i}"/>' for i in range(passed)]
    cases += [f'<testcase classname="t" name="{n}"><failure/></testcase>' for n in failed]
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"<testsuites><testsuite>{''.join(cases)}</testsuite></testsuites>")
    return path


def a_run(tmp_path, passed=12500, failed=(), complete=True):
    junit(tmp_path / "run" / "junit.xml", passed, failed)
    (tmp_path / "run" / "records").mkdir(exist_ok=True)
    (tmp_path / "run" / "records" / "r.json").write_text(json.dumps({"complete": complete}))
    return tmp_path / "run"


def test_green_red_and_unfinished(tmp_path):
    no_last = tmp_path / "none.xml"
    assert verdict.reasons(a_run(tmp_path), no_last, False) == []
    assert verdict.reasons(a_run(tmp_path, failed=["boom"]), no_last, False) == ["t::boom"]
    assert verdict.reasons(a_run(tmp_path, complete=False), no_last, False) == ["the run did not finish"]
    assert verdict.reasons(tmp_path / "nothing", no_last, False) == ["the run did not finish"]


def test_tests_that_vanish_fail_the_run(tmp_path):
    last = junit(tmp_path / "last.xml", 12900)
    run = a_run(tmp_path, passed=12507)

    assert "only 12507 tests collected" in verdict.reasons(run, last, False)[0]
    assert verdict.reasons(run, last, True) == []
    assert verdict.reasons(a_run(tmp_path, passed=12850), last, False) == []
    assert verdict.reasons(a_run(tmp_path, passed=11000), tmp_path / "none.xml", False)


def fake_gh(tmp_path, monkeypatch, body):
    gh = tmp_path / "bin" / "gh"
    gh.parent.mkdir(exist_ok=True)
    gh.write_text("#!/bin/sh\n" + body)
    gh.chmod(0o755)
    monkeypatch.setenv("PATH", f"{gh.parent}{os.pathsep}{os.environ['PATH']}")


RED = """case "$*" in
  "run list"*) echo '[{"conclusion":"failure","databaseId":7,"url":"https://example.invalid/run/7","headSha":"abcdef0123"}]';;
  *annotations) echo '[{"title":"full-suite","message":"t::boom"},{"title":"","message":"exit code 1"}]';;
  *jobs) echo '{"jobs":[{"id":9}]}';;
esac
"""


def test_the_line_names_what_failed(tmp_path, monkeypatch):
    fake_gh(tmp_path, monkeypatch, RED)

    assert day.line("o/r") == ("Full test suite on main: RED (abcdef0) https://example.invalid/run/7\n"
                               "  t::boom")


def test_green_and_no_answer(tmp_path, monkeypatch):
    fake_gh(tmp_path, monkeypatch, """echo '[{"conclusion":"success","headSha":"abcdef0123"}]'\n""")
    assert day.line("o/r") == "Full test suite on main: green (abcdef0)."

    fake_gh(tmp_path, monkeypatch, "exit 1\n")
    assert day.line("o/r") == "Full test suite on main: not known."

    monkeypatch.setattr(day, "SECONDS", 0.5)
    fake_gh(tmp_path, monkeypatch, "exec sleep 30\n")
    assert day.line("o/r") == "Full test suite on main: not known."


def test_an_installed_project_sees_nothing(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(day.project_paths, "install_root", lambda: tmp_path)
    (tmp_path / ".autonomous-team").mkdir()
    (tmp_path / "engine").mkdir()
    assert day.main(["o/r"]) == 0  # no manifest: a project
    (tmp_path / "engine" / "manifest.json").write_text("{}")
    (tmp_path / ".autonomous-team" / "engine-install.json").write_text("{}")
    assert day.main(["o/r"]) == 0  # installed into the root

    assert capsys.readouterr().out == ""
