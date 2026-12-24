/**
 * engineRoot(): the engine folder, in each way an engine can sit on disk.
 */
import { afterEach, describe, expect, it } from "bun:test";
import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const SOURCE = resolve(fileURLToPath(import.meta.url), "../../../src/config/repo-root.ts");
let tmp = "";
afterEach(() => rmSync(tmp, { recursive: true, force: true }));

function install(engine: string): void {
  mkdirSync(join(engine, "ts-backend", "src", "config"), { recursive: true });
  cpSync(SOURCE, join(engine, "ts-backend", "src", "config", "repo-root.ts"));
}

function git(cwd: string, ...args: string[]): void {
  const r = Bun.spawnSync(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { cwd });
  expect(r.exitCode).toBe(0);
}

/** engineRoot() and repoRoot() as seen by *engine*'s own copy, from another folder. */
function ask(engine: string, env: Record<string, string>): string[] {
  const mod = join(engine, "ts-backend", "src", "config", "repo-root.ts");
  const code = `const m = await import(${JSON.stringify(mod)}); console.log(m.engineRoot()); console.log(m.repoRoot());`;
  const base = { ...process.env } as Record<string, string>;
  delete base["AF_REPO_ROOT"];
  delete base["AUTONOMOUS_TEAM_REPO_ROOT"];
  const r = Bun.spawnSync([process.execPath, "-e", code], { cwd: tmpdir(), env: { ...base, ...env } });
  return r.stdout.toString().trim().split("\n");
}

function project(engineDir: string): { root: string; engine: string } {
  tmp = realpathSync(mkdtempSync(join(tmpdir(), "fx-engine-root-")));
  const root = join(tmp, "project");
  const engine = join(root, engineDir);
  install(engine);
  git(root, "init", "-q");
  git(root, "add", "-A");
  git(root, "commit", "-q", "-m", "base");
  return { root, engine };
}

describe("engineRoot()", () => {
  it("is the checkout when the engine is the checkout", () => {
    const { root, engine } = project(".");
    expect(ask(engine, {})).toEqual([root, root]);
  });

  it("is the engine folder of a project, not the project, whatever AF_REPO_ROOT says", () => {
    const { root, engine } = project(".fulcrumaxe/engine");
    expect(ask(engine, {})).toEqual([engine, root]);
    expect(ask(engine, { AF_REPO_ROOT: root })).toEqual([engine, root]);
  });

  it("does not take the repository around an engine folder that has no .git of its own", () => {
    const { engine } = project("vendor/fulcrumaxe");
    expect(ask(engine, {})).toEqual([engine, engine]);
  });

  it("lets AUTONOMOUS_TEAM_REPO_ROOT win over AF_REPO_ROOT", () => {
    const { root, engine } = project(".");
    expect(ask(engine, { AUTONOMOUS_TEAM_REPO_ROOT: join(root, "a"), AF_REPO_ROOT: join(root, "b") })[1]).toBe(
      join(root, "a"),
    );
  });

  it("is the worktree's own engine in a builder's worktree", () => {
    const { root } = project(".fulcrumaxe/engine");
    const wt = join(tmp, "builder");
    git(root, "worktree", "add", "-q", "--detach", wt);
    const engine = join(wt, ".fulcrumaxe", "engine");
    expect(ask(engine, {})).toEqual([engine, wt]);
  });
});
