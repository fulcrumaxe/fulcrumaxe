/**
 * The TUI's resolver finds the project by where its own file lies, in both
 * layouts, and refuses when the project names no repository. A slug in the
 * engine's own folder is never taken instead.
 */
import { afterEach, describe, expect, it } from 'vitest';
import { cpSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SOURCE = resolve(fileURLToPath(import.meta.url), '../../../src/config/repo.ts');
const OVERRIDES = ['AUTONOMOUS_TEAM_REPO_ROOT', 'AF_REPO_ROOT'] as const;
const saved = OVERRIDES.map((name) => [name, process.env[name]] as const);
let tmp = '';

afterEach(() => {
  for (const [name, value] of saved) {
    if (value === undefined) delete process.env[name];
    else process.env[name] = value;
  }
  rmSync(tmp, { recursive: true, force: true });
});

async function install(engineDir: string, config: object) {
  for (const name of OVERRIDES) delete process.env[name];
  tmp = realpathSync(mkdtempSync(join(tmpdir(), 'tui-layout-')));
  const root = join(tmp, 'project');
  const engine = join(root, engineDir);
  const copy = join(engine, 'tui', 'src', 'config', 'repo.ts');
  mkdirSync(dirname(copy), { recursive: true });
  cpSync(SOURCE, copy);
  mkdirSync(join(root, '.autonomous-team'), { recursive: true });
  writeFileSync(join(root, '.autonomous-team', 'config.json'), JSON.stringify(config));
  if (engine !== root) {
    mkdirSync(join(engine, '.autonomous-team'), { recursive: true });
    writeFileSync(join(engine, '.autonomous-team', 'config.json'), JSON.stringify({ repo: 'engine/own' }));
  }
  const module = (await import(/* @vite-ignore */ copy)) as { resolveRepo: () => string };
  return { root, resolveRepo: module.resolveRepo };
}

describe.each([
  ['the engine is the project', '.'],
  ['the engine is in a folder of it', '.fulcrumaxe/engine'],
])('the TUI resolver when %s', (_name, engineDir) => {
  it("reads the project's address", async () => {
    const { resolveRepo } = await install(engineDir, { repo: 'acme/widget' });
    expect(resolveRepo()).toBe('acme/widget');
  });

  it("refuses without one and names the project's file", async () => {
    const { root, resolveRepo } = await install(engineDir, {});
    expect(() => resolveRepo()).toThrow(join(root, '.autonomous-team', 'config.json'));
  });
});
