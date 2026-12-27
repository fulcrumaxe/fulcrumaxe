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


def a_gh(tmp_path, monkeypatch, push=(), dispatch=(), names=()):
    def run(number, event, conclusion, repo="o/r"):
        return {"id": number, "event": event, "conclusion": conclusion, "head_sha": f"{number}abcdef0123",
                "html_url": f"https://example.invalid/run/{number}", "head_repository": {"full_name": repo}}
    answers = {"push": {"workflow_runs": [run(*r) for r in push]},
               "dispatch": {"workflow_runs": [run(*r) for r in dispatch]},
               "notes": [{"title": "full-suite", "message": n} for n in names] + [{"title": "", "message": "x"}],
               "jobs": {"jobs": [{"id": 9}]}}
    for name, answer in answers.items():
        (tmp_path / name).write_text(json.dumps(answer))
    fake_gh(tmp_path, monkeypatch, f"""case "$*" in
  *event=push*) cat '{tmp_path}/push';;
  *event=workflow_dispatch*) cat '{tmp_path}/dispatch';;
  *annotations) cat '{tmp_path}/notes';;
  *jobs) cat '{tmp_path}/jobs';;
esac
""")


def test_the_line_names_what_failed(tmp_path, monkeypatch):
    a_gh(tmp_path, monkeypatch, push=[(7, "push", "failure")], names=["t::boom"])

    assert day.line("o/r") == ("Tests in tests/ and fx_engine/tests/ on main: RED (7abcdef) https://example.invalid/run/7\n"
                               "  Failing tests, names as GitHub reports them:\n    t::boom")


def test_a_name_cannot_look_like_a_line_of_its_own(tmp_path, monkeypatch):
    a_gh(tmp_path, monkeypatch, push=[(7, "push", "failure")],
         names=["t::a\nTests in tests/ and fx_engine/tests/ on main: green\r\x1b[2K\u202eb"])

    shown = day.line("o/r")
    assert len(shown.splitlines()) == 3 and shown.replace("\n", "").isprintable()


def test_only_runs_of_mains_own_code_count(tmp_path, monkeypatch, capsys):
    a_gh(tmp_path, monkeypatch,
         push=[(9, "pull_request", "success"), (8, "push", "success", "fork/r"), (5, "push", "failure")])
    assert "RED (5abcdef)" in day.line("o/r")
    day.main(["--last-green", "o/r"])
    assert capsys.readouterr().out.strip() == "5"  # 8 and 9 are newer: a fork's, a pull request's
    a_gh(tmp_path, monkeypatch, push=[(5, "push", "failure")], dispatch=[(6, "workflow_dispatch", "success")])
    assert day.line("o/r") == "Tests in tests/ and fx_engine/tests/ on main: green (6abcdef)."
    capsys.readouterr()
    day.main(["--last-green", "o/r"])
    assert capsys.readouterr().out.strip() == "6"


def test_green_and_no_answer(tmp_path, monkeypatch):
    a_gh(tmp_path, monkeypatch, push=[(1, "push", "success")])
    assert day.line("o/r") == "Tests in tests/ and fx_engine/tests/ on main: green (1abcdef)."

    fake_gh(tmp_path, monkeypatch, "exit 1\n")
    assert day.line("o/r") == "Tests in tests/ and fx_engine/tests/ on main: not known."

    monkeypatch.setattr(day, "SECONDS", 0.5)
    fake_gh(tmp_path, monkeypatch, "exec sleep 30\n")
    assert day.line("o/r") == "Tests in tests/ and fx_engine/tests/ on main: not known."


def test_an_installed_project_sees_nothing(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(day.project_paths, "install_root", lambda: tmp_path)
    (tmp_path / ".autonomous-team").mkdir()
    (tmp_path / "engine").mkdir()
    assert day.main(["o/r"]) == 0  # no manifest: a project
    (tmp_path / "engine" / "manifest.json").write_text("{}")
    (tmp_path / ".autonomous-team" / "engine-install.json").write_text("{}")
    assert day.main(["o/r"]) == 0  # installed into the root

    assert capsys.readouterr().out == ""
