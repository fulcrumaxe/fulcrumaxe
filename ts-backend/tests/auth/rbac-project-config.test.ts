/**
 * The route check reads the project's role rules in both layouts, and rules it
 * cannot read refuse.
 */
import { afterEach, describe, expect, it } from "bun:test";
import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { sha256 } from "../../src/rbac/rbac.js";

const SOURCE = resolve(fileURLToPath(import.meta.url), "../../..");
const VIEWER = { rbac: { keys: { [sha256("viewer-token")]: "viewer" } } };
let tmp = "";
afterEach(() => rmSync(tmp, { recursive: true, force: true }));

/** The status a viewer's POST gets from the engine's own copy, or 200 when let through. */
function postAsViewer(engineDir: string, config: string | null): string {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), "fx-rbac-")));
  const root = join(tmp, "project");
  const engine = join(root, engineDir);
  cpSync(join(SOURCE, "src"), join(engine, "ts-backend", "src"), { recursive: true });
  mkdirSync(join(root, ".autonomous-team"), { recursive: true });
  if (config !== null) writeFileSync(join(root, ".autonomous-team", "config.json"), config);
  if (engine !== root) {
    // The engine's own config has no rules; it must not be the one that is read.
    mkdirSync(join(engine, ".autonomous-team"), { recursive: true });
    writeFileSync(join(engine, ".autonomous-team", "config.json"), "{}");
  }
  const code = `
    const m = await import(${JSON.stringify(join(engine, "ts-backend", "src", "middleware", "rbac-check.ts"))});
    const c = { req: { header: () => "Bearer viewer-token" }, json: (_body, status) => ({ status }) };
    console.log("status=" + (m.checkRbac(c, "POST", "/budget/init")?.status ?? 200));`;
  const env = { ...process.env, HOME: tmp, AF_REPO_ROOT: tmp, AUTONOMOUS_TEAM_REPO_ROOT: tmp };
  return Bun.spawnSync([process.execPath, "-e", code], { cwd: tmp, env }).stdout.toString().trim();
}

describe.each([
  ["the engine is the project", "."],
  ["the engine is in a folder of it", ".fulcrumaxe/engine"],
])("role rules when %s", (_name, dir) => {
  it("refuses a role the project's rules do not allow", () => {
    expect(postAsViewer(dir, JSON.stringify(VIEWER))).toBe("status=403");
  }, 60_000);

  it.each([
    ["broken JSON", "{"],
    ["a list instead of an object", "[]"],
    ["an rbac section that is text", '{"rbac": "on"}'],
    ["a role whose rules are not a list", '{"rbac": {"roles": {"viewer": {"allow": "*"}}}}'],
    ["a key without a role name", '{"rbac": {"keys": {"abc": 1}}}'],
  ])("refuses on %s", (_what, config) => {
    expect(postAsViewer(dir, config)).toBe("status=403");
  }, 60_000);

  it.each([
    ["has no rbac section", "{}"],
    ["has an empty one", '{"rbac": null}'],
    ["has no config file", null],
  ])("lets the request through when the project %s", (_what, config) => {
    expect(postAsViewer(dir, config)).toBe("status=200");
  }, 60_000);
});
