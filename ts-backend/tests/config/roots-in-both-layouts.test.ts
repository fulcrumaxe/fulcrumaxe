/**
 * The roots the loop and the control plane settle on, measured in a scratch
 * project in both layouts: the engine is the project, or it sits in
 * <project>/.fulcrumaxe/engine. Each used to walk one folder too far up and
 * read nothing of the project's, the cloud gate's switch included.
 */
import { afterEach, describe, expect, it } from "bun:test";
import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const SOURCE = resolve(fileURLToPath(import.meta.url), "../../..");
let tmp = "";
afterEach(() => rmSync(tmp, { recursive: true, force: true }));

function git(cwd: string, ...args: string[]): void {
  const r = Bun.spawnSync(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { cwd });
  expect(r.exitCode).toBe(0);
}

/** A project with the cloud gate switched on, its engine in *engineDir*. */
function project(engineDir: string): { root: string; engine: string } {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), "fx-roots-")));
  const root = join(tmp, "project");
  const engine = join(root, engineDir);
  cpSync(join(SOURCE, "src"), join(engine, "ts-backend", "src"), { recursive: true });
  mkdirSync(join(root, ".autonomous-team"), { recursive: true });
  writeFileSync(
    join(root, ".autonomous-team", "config.json"),
    JSON.stringify({ repo: "acme/widget", gates: { roots_probe: true }, cloud_bridge: { operate: true } }),
  );
  if (engine !== root) {
    // An engine folder with a slug of its own must never be asked.
    mkdirSync(join(engine, ".autonomous-team"), { recursive: true });
    writeFileSync(join(engine, ".autonomous-team", "config.json"), JSON.stringify({ repo: "engine/own" }));
  }
  git(root, "init", "-q");
  git(root, "add", "-A");
  git(root, "commit", "-q", "-m", "base");
  return { root, engine };
}

/** What the engine's own copies answer, run from another folder. */
function ask(engine: string): string {
  const src = join(engine, "ts-backend", "src");
  const code = `
    const step5 = await import(${JSON.stringify(join(src, "loop", "loop-phased-step5.ts"))});
    console.log("operate=" + step5.cloudOperateOn());
    const slug = await import(${JSON.stringify(join(src, "config", "repo.ts"))});
    console.log("repo=" + slug.resolveCodeRepo());
    const cp = Bun.spawnSync([process.execPath, ${JSON.stringify(join(src, "spawn", "control-plane.ts"))}, "get", "gates.roots_probe"]);
    console.log("gate=" + cp.stdout.toString().trim());`;
  const env = { ...process.env } as Record<string, string>;
  for (const name of ["AF_REPO_ROOT", "AUTONOMOUS_TEAM_REPO_ROOT", "AF_CONTROL_PLANE_CONFIG"]) delete env[name];
  env["AUTONOMOUS_TEAM_REPO"] = "acme/widget";
  env["AUTONOMOUS_TEAM_STATE_DIR"] = join(tmp, "state");
  env["HOME"] = tmp;
  return Bun.spawnSync([process.execPath, "-e", code], { cwd: tmp, env }).stdout.toString();
}

/** What the engine's resolver says once the project names no repository. */
function askWithoutAddress(engine: string): string {
  const code = `
    const slug = await import(${JSON.stringify(join(engine, "ts-backend", "src", "config", "repo.ts"))});
    try { console.log("repo=" + slug.resolveRepo()); } catch (e) { console.log("refused: " + e.message); }`;
  const env = { ...process.env } as Record<string, string>;
  for (const name of ["AF_REPO_ROOT", "AUTONOMOUS_TEAM_REPO_ROOT"]) delete env[name];
  env["AUTONOMOUS_TEAM_REPO"] = "someone/else";
  env["HOME"] = tmp;
  return Bun.spawnSync([process.execPath, "-e", code], { cwd: tmp, env }).stdout.toString();
}

describe("roots in both layouts", () => {
  for (const [name, dir] of [["the engine is the project", "."], ["the engine is in a folder of it", ".fulcrumaxe/engine"]]) {
    it(`refuses, naming the project's files, without an address when ${name}`, () => {
      const { root, engine } = project(dir);
      writeFileSync(join(root, ".autonomous-team", "config.json"), "{}");
      const out = askWithoutAddress(engine);
      expect(out).toContain("refused: No repository is set");
      expect(out).toContain(join(root, ".autonomous-team", "config.json"));
      expect(out).not.toContain("repo=");
    }, 60_000);
  }

  for (const [name, dir] of [["the engine is the project", "."], ["the engine is in a folder of it", ".fulcrumaxe/engine"]]) {
    it(`reads the project's config when ${name}`, () => {
      const { engine } = project(dir);
      const out = ask(engine);
      expect(out).toContain("operate=true");
      expect(out).toContain("repo=acme/widget");
      expect(out.toLowerCase()).toContain("gate=true");
    }, 60_000);
  }
});
