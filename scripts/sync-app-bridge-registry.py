#!/usr/bin/env python3
"""Vendor the cloud's workspace-app bridge registry and render the app-builder reference from it.

  sync-app-bridge-registry.py --cloud PATH --commit SHA   extract from a cloud checkout, rewrite registry.json + stamp, render
  sync-app-bridge-registry.py --render                    re-render the reference from the vendored registry
  sync-app-bridge-registry.py --check                     offline: stamp, registry and rendered reference must agree, the template lint must pass
  sync-app-bridge-registry.py --check --cloud PATH        also: a fresh extraction from the cloud must equal the vendored registry

The registry (schemas/app-bridge/registry.json) is read out of the cloud's TypeScript sources: the bridge op table, the app
scopes, the error codes (shell, server, publish-time, backend runner), and the numeric constants. Nothing in it is typed by hand.
The reference (.agents/skills/app-builder/reference.md) is rendered from reference.src.md: tables come from the registry, and
every figure in the prose is a {{c:key}} placeholder, so a prose statement cannot drift from a constant.

Facts the cloud has frozen as design but not yet landed in code live in DESIGN below. They render with a "not yet in the cloud code"
label, and an op that is not in the registry renders as "not available at this snapshot".
Exit codes: 0 ok, 1 out of sync or lint failure, 2 bad input.
"""
import argparse
import ast
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENDOR = ROOT / "schemas" / "app-bridge"
REGISTRY = VENDOR / "registry.json"
STAMP = VENDOR / "registry.stamp"
SKILL = ROOT / ".agents" / "skills" / "app-builder"
TEMPLATE = SKILL / "reference.src.md"
REFERENCE = SKILL / "reference.md"
CLOUD_REPO = "fulcrumaxe/fulcrumaxe-cloud"
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")

SOURCES = {
    "ops": "packages/api/src/appBridge/ops.ts",
    "bridge": "packages/api/src/appBridge/bridge.ts",
    "manifest": "packages/app-manifest/src/manifest.ts",
    "bundle": "packages/app-manifest/src/bundle.ts",
    "shell": "apps/workspace/shell/core/apps-bridge-schema.js",
    "backend": "packages/runner-protocol/src/appBackendJobs.ts",
    "calls": "packages/db/src/appBridge.ts",
    "usercontent": "apps/web/lib/usercontent/serve.ts",
    "ticket": "apps/web/lib/usercontent/ticket.ts",
}

# Frozen by the cloud's design, not yet in its code. Every value renders with that label (see render_const).
DESIGN = {
    "identity_token_max_life": "300 seconds",
    "backend_call_token_life": "120 seconds",
    "backend_request_body": "1 MiB",
    "backend_response_body": "4 MiB",
    "backend_call_timeout": "25 seconds",
    "backend_restarts": "5 restarts in 10 minutes",
    "backend_abuse": "90% of the CPU quota for 10 minutes",
}
# Ops the design promises that the table may not hold yet; each renders as available or not from the registry.
PENDING_OPS = ["engine.timeline", "engine.listRepos", "engine.getRepo", "backend.fetch", "identity.token"]


class SyncError(Exception):
    pass


def sha256(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


# --- extraction -------------------------------------------------------------------------------------------------------


def _num(expr: str) -> int:
    """Evaluate a literal like `5 * 1024 * 1024` or `30_000`; anything else is refused."""
    try:
        tree = ast.parse(expr.strip().replace("_", ""), mode="eval")
    except SyntaxError as e:
        raise SyncError(f"not a plain number expression: {expr!r}") from e
    def ev(n):
        if isinstance(n, ast.Constant) and isinstance(n.value, int):
            return n.value
        if isinstance(n, ast.BinOp) and isinstance(n.op, (ast.Mult, ast.Add)):
            return ev(n.left) * ev(n.right) if isinstance(n.op, ast.Mult) else ev(n.left) + ev(n.right)
        raise SyncError(f"not a plain number expression: {expr!r}")
    return ev(tree.body)


def _grab(text: str, pattern: str, what: str) -> re.Match:
    m = re.search(pattern, text, re.S)
    if not m:
        raise SyncError(f"cannot find {what} in the cloud source (did its shape change?)")
    return m


def _strs(blob: str) -> list[str]:
    return re.findall(r'"([^"]*)"', blob)


def _const(text: str, name: str) -> int:
    return _num(_grab(text, rf"export const {name}\s*(?::[^=]+)?=\s*([0-9_ *+]+);", name).group(1))


def _object_nums(text: str, name: str) -> dict:
    body = _grab(text, rf"{name}\s*=\s*\{{(.*?)\}}\s*as const", name).group(1)
    return {k: _num(v) for k, v in re.findall(r"(\w+):\s*([0-9_ *+]+?)\s*(?:,|$)", body.strip().replace("\n", ","))}


def _union(text: str, name: str) -> list[str]:
    return _strs(_grab(text, rf"export const {name} = \[(.*?)\] as const", name).group(1))


def extract_ops(text: str) -> list[dict]:
    block = _grab(text, r"export const OP_TABLE[^=]*=\s*\[(.*?)\n\];", "OP_TABLE").group(1).replace("...LIST", '"limit", "cursor"')
    rows = []
    for line in block.splitlines():
        s = line.strip()
        m = re.match(r'read\("([^"]+)", "([^"]+)", "([^"]+)", "([^"]+)"(?:, \[([^\]]*)\])?(?:, \[([^\]]*)\])?\)', s)
        if m:
            op, scope, route, surface, params, keys = m.groups()
            rows.append({"op": op, "class": "dispatch", "scope": scope, "route": route, "surface": surface, "writes": False,
                         "params": _strs(params or ""), "input_keys": _strs(keys or "")})
            continue
        m = re.match(r'\{ op: "([^"]+)", cls: "(\w+)", scope: "([^"]+)", (?:operationId: "([^"]+)", )?surface: "(\w+)", writes: (true|false), '
                     r'params: \[([^\]]*)\], input: "\w+", inputKeys: \[([^\]]*)\] \}', s)
        if m:
            op, cls, scope, route, surface, writes, params, keys = m.groups()
            rows.append({"op": op, "class": cls, "scope": scope, "route": route, "surface": surface, "writes": writes == "true",
                         "params": _strs(params), "input_keys": _strs(keys)})
    expected = len(re.findall(r'^\s*(?:read\(|\{ op:)', block, re.M))
    if not rows or len(rows) != expected:
        raise SyncError(f"parsed {len(rows)} op rows but the table has {expected}")
    return rows


def extract_reserved_secrets(text: str) -> dict:
    """The cloud's RESERVED_SECRET_NAME regex, split into its exact names and its prefixes. A new shape is refused, not guessed at."""
    m = _grab(text, r"const RESERVED_SECRET_NAME = /\^\(\?:([A-Z_|]+)\)\$\|\^\(\?:([A-Z_|]+)\)/(\w*);", "RESERVED_SECRET_NAME")
    exact, prefixes = m.group(1).split("|"), m.group(2).split("|")
    if m.group(3) != "i" or not all(p.endswith("_") for p in prefixes) or any(n.endswith("_") for n in exact):
        raise SyncError("RESERVED_SECRET_NAME changed shape (flags, or a name/prefix mix-up); update the extractor")
    return {"reserved_secret_names": exact, "reserved_secret_prefixes": prefixes, "reserved_secret_case_insensitive": True}


def extract(cloud: Path) -> tuple[dict, dict]:
    """Return (registry, source file hashes) from a cloud checkout. Symlinked sources are refused."""
    if not cloud.is_dir():
        raise SyncError(f"--cloud is not a directory: {cloud}")
    root = cloud.resolve()
    texts, hashes = {}, {}
    for key, rel in SOURCES.items():
        p = root / rel
        cur = root
        for part in Path(rel).parts:
            cur = cur / part
            if cur.is_symlink():
                raise SyncError(f"refusing symlink in the cloud source: {cur}")
        if not p.is_file():
            raise SyncError(f"cloud source not found: {rel}")
        data = p.read_bytes()
        texts[key], hashes[rel] = data.decode("utf-8"), sha256(data)
    ops = extract_ops(texts["ops"])
    scopes = _union(texts["manifest"], "APP_SCOPES")
    shell_ops = _strs(_grab(texts["shell"], r"export const OPS = Object\.freeze\(\[(.*?)\]\)", "shell OPS").group(1))
    dispatch = [r["op"] for r in ops if r["class"] == "dispatch"]
    if shell_ops != dispatch:
        raise SyncError("the shell's op list and the server's dispatch ops differ; the cloud is mid-change, sync a later commit")
    for r in ops:
        if r["scope"] not in scopes:
            raise SyncError(f"op {r['op']} names scope {r['scope']} that APP_SCOPES lacks")
    msgs = dict(re.findall(r'^\s*(\w+):\s*"([^"]*)",?$', _grab(texts["shell"], r"export const ERROR_MESSAGES = Object\.freeze\(\{(.*?)\}\)", "ERROR_MESSAGES").group(1), re.M))
    refusals = {c: int(s) for c, s in re.findall(r'^\s*(\w+):\s*\[(\d+),', _grab(texts["bridge"], r"const REFUSALS = \{(.*?)\} as const", "REFUSALS").group(1), re.M)}
    bundle_codes = _strs(_grab(texts["bundle"], r"export type BundleErrorCode =(.*?);", "BundleErrorCode").group(1))
    be = texts["backend"]
    csp = _grab(texts["usercontent"], r"export const USERCONTENT_CSP = [^`]*`([^`]*)`", "USERCONTENT_CSP").group(1)
    registry = {
        "ops": ops,
        "scopes": scopes,
        "errors": {
            "shell": msgs,
            "server_status": refusals,
            "scope_refusal_pattern": "scope_not_approved:<scope>",
            "bundle": bundle_codes,
            "backend_states": _union(be, "APP_BACKEND_STATES"),
            "backend_state_codes": _union(be, "APP_BACKEND_STATE_CODES"),
            "backend_stop_reasons": _union(be, "APP_BACKEND_STOP_REASONS"),
        },
        "constants": {
            "bundle": _object_nums(texts["bundle"], "BUNDLE_LIMITS"),
            "bundle_layout": {
                "backend_dir": _grab(texts["bundle"], r'export const BACKEND_DIR = "([^"]+)";', "BACKEND_DIR").group(1),
                "reserved_path": _grab(texts["bundle"], r'f\.path === "([^"]+)"\) return \{ ok: false, code: "path_reserved"', "the path_reserved rule").group(1),
            },
            "bridge": {
                "protocol_version": _const(texts["shell"], "PROTOCOL_VERSION"),
                "message_chars": _const(texts["shell"], "MAX_MESSAGE_CHARS"),
                "window_per_minute": _const(texts["shell"], "WINDOW_CAP_PER_MINUTE"),
                "install_per_day": _const(texts["calls"], "BRIDGE_CALLS_PER_DAY"),
            },
            "ticket_ttl_ms": _const(texts["ticket"], "TICKET_TTL_MS"),
            "backend": {**_object_nums(be, "APP_BACKEND_CEILINGS"), "job_bytes": _const(be, "APP_BACKEND_MAX_JOB_BYTES"),
                        "secret_value_chars": _const(be, "APP_BACKEND_SECRET_VALUE_MAX_CHARS")},
        },
        "backend_runner": {"capability": _grab(be, r'APP_BACKEND_CAPABILITY = "(\w+)"', "capability").group(1), "job_kinds": _union(be, "APP_BACKEND_JOB_KINDS"),
                           **extract_reserved_secrets(be)},
        "usercontent_csp": csp,
    }
    return registry, hashes


def dump(obj) -> str:
    return json.dumps(obj, indent=2, sort_keys=True) + "\n"


# --- rendering --------------------------------------------------------------------------------------------------------


def _bytes(n: int) -> str:
    return f"{n // 1048576} MiB" if n % 1048576 == 0 else f"{n // 1024} KiB" if n % 1024 == 0 else f"{n} bytes"


def const_table(reg: dict) -> dict[str, str]:
    c = reg["constants"]
    b, br, be = c["bundle"], c["bridge"], c["backend"]
    t = {
        "bundle.frontend": _bytes(b["frontendBytes"]), "bundle.backend": _bytes(b["backendBytes"]), "bundle.files": f"{b['files']} files",
        "bundle.file": _bytes(b["fileBytes"]), "bridge.protocol_version": str(br["protocol_version"]),
        "bridge.message": f"{br['message_chars']} characters", "bridge.window": f"{br['window_per_minute']} calls a minute",
        "bridge.install_day": f"{br['install_per_day']} calls in 24 hours", "ticket.ttl": f"{c['ticket_ttl_ms'] // 1000} seconds",
        "backend.memory": f"{be['memory_mb']} MB", "backend.tasks": f"{be['tasks']} tasks", "backend.cpu": f"{be['cpu_percent']}% of one CPU",
        "backend.disk": f"{be['disk_mb']} MB",
        "backend.reserved_names": ", ".join(f"`{n}`" for n in reg["backend_runner"]["reserved_secret_names"]),
        "backend.reserved_prefixes": ", ".join(f"`{n}*`" for n in reg["backend_runner"]["reserved_secret_prefixes"]), "backend.job": f"{be['job_bytes']} bytes", "backend.secret": f"{be['secret_value_chars']} characters",
    }
    for k, v in DESIGN.items():
        t[f"design.{k}"] = f"{v} (design, not yet in the cloud code)"
    return t


def _row(cells) -> str:
    return "| " + " | ".join(cells) + " |"


def tables(reg: dict) -> dict[str, str]:
    ops, scopes, err = reg["ops"], reg["scopes"], reg["errors"]
    t = {}
    t["ops_table"] = "\n".join([_row(["op", "class", "scope", "surface", "writes", "path args", "other args"]), _row(["---"] * 7)] + [
        _row([f"`{o['op']}`", o["class"], f"`{o['scope']}`", o["surface"], "yes" if o["writes"] else "no", ", ".join(f"`{p}`" for p in o["params"]) or "-",
              ", ".join(f"`{k}`" for k in o["input_keys"]) or "-"]) for o in ops])
    t["scopes_table"] = "\n".join([_row(["scope", "ops it allows"]), _row(["---", "---"])] + [
        _row([f"`{s}`", ", ".join(f"`{o['op']}`" for o in ops if o["scope"] == s) or "none at this snapshot"]) for s in scopes])
    rows = [_row(["code", "status from the server", "what the app is told"]), _row(["---"] * 3)]
    for code, msg in err["shell"].items():
        st = err["server_status"].get(code)
        rows.append(_row([f"`{code}`", str(st) if st else "-", msg]))
    rows.append(_row([f"`{err['scope_refusal_pattern']}`", "403", "the shell maps it to `scope_not_approved`"]))
    t["errors_table"] = "\n".join(rows)
    t["reviewer_scopes"] = "\n".join([_row(["scope", "ops it allows", "changes data", "ask the author"]), _row(["---"] * 4)] + [
        _row([f"`{s}`", ", ".join(f"`{o['op']}`" for o in ops if o["scope"] == s) or "none at this snapshot",
              "yes" if any(o["writes"] for o in ops if o["scope"] == s) else "no",
              "which button or action makes the call, and why a read scope is not enough" if any(o["writes"] for o in ops if o["scope"] == s)
              else "which screen needs it" if any(o["scope"] == s for o in ops) else "what it is for; the lint cannot check it"])
        for s in scopes])
    t["bundle_errors"] = ", ".join(f"`{c}`" for c in err["bundle"])
    t["backend_codes"] = "\n".join(f"- {label}: " + ", ".join(f"`{c}`" for c in err[k]) for label, k in
                                   [("states", "backend_states"), ("state codes", "backend_state_codes"), ("stop reasons", "backend_stop_reasons")])
    t["runner_capability"] = reg["backend_runner"]["capability"]
    t["usercontent_csp"] = "```\n" + reg["usercontent_csp"] + "\n```"
    have = {o["op"] for o in ops}
    t["pending_ops"] = "\n".join(
        f"- `{op}`: " + ("in the op table above." if op in have else "not in the op table at this snapshot. Do not call it; the shell would refuse it.")
        for op in PENDING_OPS)
    return t


def render(template: str, reg: dict) -> str:
    consts, tabs = const_table(reg), tables(reg)

    def sub(m):
        kind, _, key = m.group(1).partition(":")
        if kind == "c":
            if key not in consts:
                raise SyncError(f"unknown constant {key!r} in the template")
            return consts[key]
        raise SyncError(f"bad placeholder {m.group(0)}")

    out = re.sub(r"\{\{(c:[a-z_.]+)\}\}", sub, template)

    def table(m):
        if m.group(1) not in tabs:
            raise SyncError(f"unknown table {m.group(1)!r} in the template")
        return tabs[m.group(1)]

    return re.sub(r"\{\{t:([a-z_]+)\}\}", table, out)


# Figures with a unit: these may not be typed in the template, only reached through a placeholder.
UNIT_NUMBER = re.compile(r"\b\d[\d_,.]*\s*(?:MB|KB|KiB|MiB|GB|s|ms|seconds?|minutes?|hours?|files?|calls?|chars?|characters|bytes|tasks?|%)(?![\w])")
KNOWN_PREFIXES = ("runs", "work_items", "repos", "discussions", "engine", "identity", "backend")


def lint_template(template: str, reg: dict) -> list[str]:
    errs = []
    bare = re.sub(r"\{\{[^}]*\}\}", "", template)
    for n, line in enumerate(bare.splitlines(), 1):
        for m in UNIT_NUMBER.finditer(line):
            errs.append(f"reference.src.md:{n}: a figure is typed by hand ({m.group(0)!r}); use a {{{{c:...}}}} placeholder")
    ops = {o["op"] for o in reg["ops"]} | set(PENDING_OPS)
    scopes = set(reg["scopes"])
    for tok in set(re.findall(r"`([^`\s]+)`", bare)):
        head = re.split(r"[.:]", tok)[0]
        if "." in tok and head in KNOWN_PREFIXES and re.fullmatch(r"[a-z_]+\.[A-Za-z_]+", tok) and tok not in ops:
            errs.append(f"`{tok}` looks like a bridge op that the registry does not have")
        if ":" in tok and head in KNOWN_PREFIXES and re.fullmatch(r"[a-z_]+(:[a-z_]+)+", tok) and tok not in scopes:
            errs.append(f"`{tok}` looks like an app scope that the registry does not have")
    if "identity.token" in {o["op"] for o in reg["ops"]} and "STATUS-PENDING-IDENTITY" in template:
        errs.append("identity.token is now in the registry: rewrite the identity-token section and drop STATUS-PENDING-IDENTITY")
    return errs


# --- stamp, check, sync -----------------------------------------------------------------------------------------------


def check(cloud: Path | None) -> list[str]:
    errs = []
    try:
        stamp = json.loads(STAMP.read_text())
        reg = json.loads(REGISTRY.read_text())
    except (OSError, ValueError) as e:
        return [f"cannot read the vendored registry or stamp: {e}"]
    if stamp.get("sha256") != sha256(REGISTRY.read_bytes()):
        errs.append("registry.json does not match the stamp sha256 (edited by hand? re-run with --cloud)")
    if REGISTRY.read_text() != dump(reg):
        errs.append("registry.json is not in its canonical form (re-run with --cloud)")
    try:
        want = render(TEMPLATE.read_text(), reg)
        errs += lint_template(TEMPLATE.read_text(), reg)
    except (OSError, SyncError) as e:
        return errs + [f"cannot render the reference: {e}"]
    if not REFERENCE.is_file() or REFERENCE.read_text() != want:
        errs.append("reference.md is out of date with the registry or its template (run --render)")
    if cloud is not None:
        try:
            fresh, hashes = extract(cloud)
        except SyncError as e:
            return errs + [str(e)]
        if fresh != reg:
            gone = sorted({o["op"] for o in fresh["ops"]} ^ {o["op"] for o in reg["ops"]})
            errs.append("the cloud's registry differs from the vendored one" + (f" (ops changed: {', '.join(gone)})" if gone else "") + "; re-sync")
        if hashes != stamp.get("source", {}).get("files"):
            errs.append("a cloud source file differs from the stamp (re-sync)")
    return errs


def sync(cloud: Path, commit: str) -> str:
    if not COMMIT_RE.match(commit or ""):
        raise SyncError(f"--commit must be 40 lowercase hex characters: {commit!r}")
    reg, hashes = extract(cloud)
    VENDOR.mkdir(parents=True, exist_ok=True)
    REGISTRY.write_text(dump(reg))
    stamp = {"sha256": sha256(REGISTRY.read_bytes()), "source": {"repo": CLOUD_REPO, "commit": commit, "files": hashes}}
    STAMP.write_text(dump(stamp))
    REFERENCE.write_text(render(TEMPLATE.read_text(), reg))
    return f"synced from {CLOUD_REPO}@{commit}"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cloud", type=Path)
    ap.add_argument("--commit")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--render", action="store_true")
    a = ap.parse_args()
    try:
        if a.check:
            errs = check(a.cloud)
            for e in errs:
                print(f"FAIL: {e}", file=sys.stderr)
            print("app bridge registry: ok" if not errs else "app bridge registry: out of sync")
            return 1 if errs else 0
        if a.render:
            REFERENCE.write_text(render(TEMPLATE.read_text(), json.loads(REGISTRY.read_text())))
            return 0
        if a.cloud is None:
            ap.error("--cloud is required unless --check or --render")
        print(sync(a.cloud, a.commit))
        return 0
    except (SyncError, OSError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
