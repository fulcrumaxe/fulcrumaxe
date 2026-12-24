import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { repoName, repoOwner, resolveRepo } from '../../src/config/repo.js';

const ENV_KEYS = ['AUTONOMOUS_TEAM_REPO_ROOT', 'AF_REPO_ROOT', 'GH_REPO', '_REPO'] as const;
let savedEnv: Record<string, string | undefined>;
let scratchDirs: string[];

beforeEach(() => {
  savedEnv = {};
  for (const key of ENV_KEYS) savedEnv[key] = process.env[key];
  for (const key of ENV_KEYS) delete process.env[key];
  scratchDirs = [];
});

afterEach(() => {
  for (const key of ENV_KEYS) {
    if (savedEnv[key] === undefined) delete process.env[key];
    else process.env[key] = savedEnv[key];
  }
  for (const dir of scratchDirs) rmSync(dir, { recursive: true, force: true });
});

function makeRoot(): string {
  const dir = mkdtempSync(join(tmpdir(), 'tui-repo-test-'));
  scratchDirs.push(dir);
  return dir;
}

function writeTeamFile(root: string, name: string, content: unknown): void {
  mkdirSync(join(root, '.autonomous-team'), { recursive: true });
  writeFileSync(join(root, '.autonomous-team', name), JSON.stringify(content));
}

describe('resolveRepo', () => {
  it('reads "repo" from config.json, whatever the environment says', () => {
    const root = makeRoot();
    writeTeamFile(root, 'config.json', { repo: 'acme/widgets' });
    process.env['AF_REPO_ROOT'] = root;
    process.env['GH_REPO'] = 'should-not-win/anything';
    expect(resolveRepo()).toBe('acme/widgets');
  });

  it('falls back to project.json', () => {
    const root = makeRoot();
    writeTeamFile(root, 'project.json', { repo: 'acme/gadgets' });
    process.env['AF_REPO_ROOT'] = root;
    expect(resolveRepo()).toBe('acme/gadgets');
  });

  it('takes nothing from GH_REPO, _REPO or the origin remote', () => {
    const root = makeRoot();
    mkdirSync(join(root, '.git'), { recursive: true });
    writeFileSync(join(root, '.git', 'config'), '[remote "origin"]\n\turl = https://github.com/forker/theirfork.git\n');
    process.env['AF_REPO_ROOT'] = root;
    process.env['GH_REPO'] = 'ghrepo/target';
    process.env['_REPO'] = 'underscore/target';
    expect(() => resolveRepo()).toThrow(/No repository is set/);
  });

  it('refuses a blank "repo" rather than handing gh an empty slug', () => {
    const root = makeRoot();
    writeTeamFile(root, 'config.json', { repo: '   ' });
    process.env['AF_REPO_ROOT'] = root;
    expect(() => resolveRepo()).toThrow(/No repository is set/);
  });
});

describe('repoOwner / repoName', () => {
  it('splits a slug into owner and name', () => {
    expect(repoOwner('acme/widgets')).toBe('acme');
    expect(repoName('acme/widgets')).toBe('widgets');
  });
});
