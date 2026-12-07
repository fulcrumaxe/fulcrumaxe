"""Permission lint for a workspace app: do the scopes in its manifest match the bridge ops its code calls?

Scans the app's front end source for the name of every bridge op in the vendored registry (schemas/app-bridge/registry.json),
maps each op to its scope, and reports two faults:

  scope_missing  a call to an op whose scope the manifest does not list (the shell would refuse it at run time)
  scope_unused   a scope the manifest lists that no call in the code needs

A call is a quoted string equal to an op name, which is how the bridge message is written (`{ op: "runs.list", ... }`).
A name built at run time cannot be matched that way, so the lint reports the likely shapes as `dynamic_call_unchecked` (file and
line) instead of staying silent: a string ending in an op family and a dot added to with `+`, a template literal with `${` in an
op position, and `.join(".")`. These are warnings. They do not change the exit code, and they do not count toward a scope.
A scope no registry op maps to (for example `backend:call`, or one whose ops the cloud has not shipped) cannot be judged from
the registry; it is listed under `unchecked`, never as unused. Backend files under the backend folder do not use the bridge
and are not scanned. Usage: python3 -m fx_engine.app_lint apps/<name>   (exit 0 clean, 1 findings, 2 bad input
or refused: it checks the app's app-spec.json first, see fx_engine/app_spec.py)
"""
from __future__ import annotations

import json
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

from fx_engine.app_bundle import registry
from fx_engine.app_spec import gate

SOURCE_SUFFIXES = {".js", ".mjs", ".cjs", ".jsx", ".ts", ".tsx", ".html", ".htm", ".json", ".svg"}


@dataclass(frozen=True)
class Finding:
    kind: str  # scope_missing | scope_unused
    scope: str
    op: str = ""
    where: str = ""  # path:line of the call

    def __str__(self) -> str:
        if self.kind == "scope_missing":
            return f"{self.where}: calls {self.op}, which needs scope {self.scope}; the manifest does not list it"
        return f"manifest lists scope {self.scope} but no call in the code needs it"


@dataclass(frozen=True)
class LintResult:
    findings: list[Finding]
    unchecked: list[str]  # declared scopes the registry has no op for
    dynamic: list[str] = field(default_factory=list)  # "path:line" of each op name built at run time (dynamic_call_unchecked)

    @property
    def ok(self) -> bool:
        return not self.findings


def find_calls(files: dict[str, str]) -> list[tuple[str, str, int]]:
    """(op, path, line) for every quoted registry op name in the given sources."""
    ops = sorted((o["op"] for o in registry()["ops"]), key=len, reverse=True)
    rx = re.compile(r"""(["'`])(%s)\1""" % "|".join(re.escape(o) for o in ops))
    return [(m.group(2), path, text.count("\n", 0, m.start()) + 1) for path, text in sorted(files.items()) for m in rx.finditer(text)]


def find_dynamic_calls(files: dict[str, str]) -> list[str]:
    """path:line for each place an op name looks to be built at run time. Literal calls are find_calls's job."""
    heads = sorted({o["op"].split(".")[0] for o in registry()["ops"]})
    head = "|".join(re.escape(h) for h in heads)
    shapes = [
        re.compile(r"""(["'`])(?:%s)\.\1\s*\+""" % head),  # "runs." + name
        re.compile(r"""(["'`])(?:%s)\1\s*\+\s*(["'`])\.""" % head),  # "runs" + ".cancel"
        re.compile(r"`(?:%s)\.[^`]*\$\{" % head),  # `runs.${name}`
        re.compile(r"\bop\s*:\s*`[^`]*\$\{"),  # { op: `${family}.list` }
        re.compile(r"""\.join\(\s*(["'`])\.\1\s*\)"""),  # [family, name].join(".")
    ]
    hits = {f"{path}:{text.count(chr(10), 0, m.start()) + 1}" for path, text in files.items() for rx in shapes for m in rx.finditer(text)}
    return sorted(hits, key=lambda w: (w.rsplit(":", 1)[0], int(w.rsplit(":", 1)[1])))


def lint(manifest: dict, files: dict[str, str]) -> LintResult:
    reg = registry()
    scope_of = {o["op"]: o["scope"] for o in reg["ops"]}
    declared = list(manifest.get("scopes", []))
    findings, used = [], set()
    for op, path, line in find_calls(files):
        used.add(scope_of[op])
        if scope_of[op] not in declared:
            findings.append(Finding("scope_missing", scope_of[op], op, f"{path}:{line}"))
    judged = set(scope_of.values())
    findings += [Finding("scope_unused", s) for s in declared if s in judged and s not in used]
    return LintResult(findings, [s for s in declared if s not in judged], find_dynamic_calls(files))


def read_sources(app_dir: Path, backend_dir: str) -> dict[str, str]:
    out = {}
    for p in sorted(app_dir.rglob("*")):
        rel = p.relative_to(app_dir)
        if p.is_symlink() or not p.is_file() or p.suffix.lower() not in SOURCE_SUFFIXES or rel.as_posix() == "manifest.json":
            continue
        if rel.as_posix().startswith(backend_dir):
            continue
        out[rel.as_posix()] = p.read_text(encoding="utf-8", errors="replace")
    return out


def main(argv: list[str]) -> int:
    if len(argv) != 1 or not Path(argv[0]).is_dir():
        print("usage: python3 -m fx_engine.app_lint <app folder>", file=sys.stderr)
        return 2
    app = Path(argv[0])
    refused = gate(app)
    for r in refused:
        print(f"REFUSED: {r}", file=sys.stderr)
    if refused:
        return 2
    try:
        manifest = json.loads((app / "manifest.json").read_text())
    except (OSError, ValueError) as e:
        print(f"cannot read manifest.json: {e}", file=sys.stderr)
        return 2
    res = lint(manifest, read_sources(app, registry()["constants"]["bundle_layout"]["backend_dir"]))
    for f in res.findings:
        print(f"FAIL: {f}")
    for w in res.dynamic:
        print(f"WARN: {w}: dynamic_call_unchecked: an op name seems to be built at run time, so the scope it needs is not checked")
    for s in res.unchecked:
        print(f"note: scope {s} has no op in the registry, so its use is not checked")
    return 0 if res.ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
