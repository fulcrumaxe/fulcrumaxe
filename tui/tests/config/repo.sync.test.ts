/**
 * Anti-drift test for the deliberate second copy of the precedence chain in
 * tui/src/config/repo.ts (see that file's docstring). Imports both resolvers
 * directly — no build-time link between the two packages is required, only
 * a test-time one — and asserts that the same project files give the same
 * answer in both, and that both refuse when the files name no repository.
 * Emptiness is part of that (D#2520).
 *
 * The "bash and Python also treat whitespace-only as absent" block (D#2536)
 * extends the same property past the two TypeScript copies. Neither bash's
 * scripts/lib/repo-resolve.sh nor Python's fx_engine/_repo.py can be imported
 * into a vitest test directly, so they're driven the same way
 * ts-backend/tests/spawn/*.parity.test.ts already drives cross-language
 * parity elsewhere in this repo: spawn the real interpreter against a copy
 * of the real source, isolated in a scratch tree (each resolver derives its
 * own repo root from its own file location, not from an env var — the
 * scratch copy is what makes that overridable per test). Neither shares
 * config.json's "repo" field with bash/TypeScript (Python reads
 * project.json instead, and with a different precedence order — see
 * fx_engine/_repo_planes.py's module docstring), but AUTONOMOUS_TEAM_REPO is
 * one literal env var both bash's _resolve_repo() and Python's _load_repo()
 * read at their own top precedence step, which is what pins the two
 * together here.
 */
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveDiscussionRepo as tuiDiscussionRepo, resolveRepo as tuiResolveRepo } from '../../src/config/repo.js';
import {
  resolveDiscussionRepo as tsBackendDiscussionRepo,
  resolveRepo as tsBackendResolveRepo,
} from '../../../ts-backend/src/config/repo.ts';

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..');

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
  const dir = mkdtempSync(join(tmpdir(), 'repo-sync-test-'));
  scratchDirs.push(dir);
  return dir;
}

/** A project whose .autonomous-team/ holds *files* (name -> content). */
function project(files: Record<string, string>): void {
  const root = makeRoot();
  mkdirSync(join(root, '.autonomous-team'), { recursive: true });
  for (const [name, content] of Object.entries(files)) writeFileSync(join(root, '.autonomous-team', name), content);
  process.env['AF_REPO_ROOT'] = root;
}

const named = (repo: string): string => JSON.stringify({ repo });

describe('the two resolvers give the same answer for the same project files', () => {
  const cases: Array<[string, Record<string, string>, string]> = [
    ['config.json', { 'config.json': named('acme/widgets') }, 'acme/widgets'],
    ['project.json only', { 'project.json': named('acme/gadgets') }, 'acme/gadgets'],
    ['config.json before project.json', { 'config.json': named('a/one'), 'project.json': named('b/two') }, 'a/one'],
    ['an empty field falls through', { 'config.json': named(''), 'project.json': named('b/two') }, 'b/two'],
    ['a blank field falls through', { 'config.json': named('   '), 'project.json': named('b/two') }, 'b/two'],
  ];
  it.each(cases)('%s', (_name, files, expected) => {
    project(files);
    process.env['GH_REPO'] = 'environment/must-not-win';
    expect(tuiResolveRepo()).toBe(expected);
    expect(tsBackendResolveRepo()).toBe(expected);
  });
});

describe('the two resolvers agree on the Discussion repository', () => {
  const both = JSON.stringify({ repo: 'a/code', discussion_repo: 'a/talk' });
  const cases: Array<[string, Record<string, string>, string]> = [
    ['its own key', { 'config.json': both }, 'a/talk'],
    ['its own key in project.json', { 'config.json': named('a/code'), 'project.json': JSON.stringify({ discussion_repo: 'b/talk' }) }, 'b/talk'],
    ['falls back to "repo"', { 'config.json': named('a/code') }, 'a/code'],
    ['nothing named', {}, ''],
  ];
  it.each(cases)('%s', (_name, files, expected) => {
    project(files);
    expect(tuiDiscussionRepo()).toBe(expected);
    expect(tsBackendDiscussionRepo()).toBe(expected);
  });
});

describe('both resolvers refuse when the project files name no repository', () => {
  const cases: Array<[string, Record<string, string>]> = [
    ['no files', {}],
    ['only blank fields', { 'config.json': named(''), 'project.json': named('  ') }],
    ['a file that is not a JSON object', { 'config.json': '[', 'project.json': named('b/two') }],
  ];
  it.each(cases)('%s', (_name, files) => {
    project(files);
    process.env['GH_REPO'] = 'environment/must-not-win';
    process.env['_REPO'] = 'environment/must-not-win';
    expect(() => tuiResolveRepo()).toThrow(/repository/);
    expect(() => tsBackendResolveRepo()).toThrow(/repository/);
  });
});

// --- bash and Python also treat whitespace-only as absent (D#2536) ---------

function makeBashRoot(): string {
  const dir = makeRoot();
  mkdirSync(join(dir, 'scripts', 'lib'), { recursive: true });
  copyFileSync(
    join(REPO_ROOT, 'scripts', 'lib', 'repo-resolve.sh'),
    join(dir, 'scripts', 'lib', 'repo-resolve.sh'),
  );
  return dir;
}

/** Source repo-resolve.sh in *root* and call `_resolve_repo`. */
function bashResolveRepo(root: string, env: Record<string, string>): { out: string; status: number } {
  try {
    const out = execFileSync('bash', ['-c', 'source scripts/lib/repo-resolve.sh && _resolve_repo'], {
      cwd: root,
      env: { ...process.env, ...env },
      encoding: 'utf-8',
    });
    return { out: out.trim(), status: 0 };
  } catch (e: unknown) {
    const err = e as { stdout?: string; status?: number };
    return { out: (err.stdout ?? '').trim(), status: typeof err.status === 'number' ? err.status : 1 };
  }
}

function makePythonRoot(): string {
  const dir = makeRoot();
  const backendDir = join(dir, 'fx_engine');
  mkdirSync(backendDir, { recursive: true });
  writeFileSync(join(backendDir, '__init__.py'), '');
  for (const f of ['_repo.py', '_repo_planes.py', '_repo_remote.py']) {
    copyFileSync(join(REPO_ROOT, 'fx_engine', f), join(backendDir, f));
  }
  return dir;
}

/**
 * Import fx_engine._repo in *root* and print REPO. A fresh, private
 * AUTONOMOUS_TEAM_STATE_DIR per call keeps this hermetic — otherwise a
 * default state dir with its own project.json would leak into the result.
 */
function pythonResolveRepo(root: string, env: Record<string, string>): { out: string; status: number } {
  const stateDir = mkdtempSync(join(tmpdir(), 'repo-sync-test-py-state-'));
  scratchDirs.push(stateDir);
  try {
    const out = execFileSync(
      'python3',
      ['-c', "import sys; sys.path.insert(0, '.'); import fx_engine._repo as m; print(m.REPO)"],
      {
        cwd: root,
        env: { ...process.env, ...env, AUTONOMOUS_TEAM_STATE_DIR: stateDir },
        encoding: 'utf-8',
      },
    );
    return { out: out.trim(), status: 0 };
  } catch (e: unknown) {
    const err = e as { status?: number };
    return { out: '', status: typeof err.status === 'number' ? err.status : 1 };
  }
}

describe('bash and Python also treat whitespace-only as absent (D#2536)', () => {
  it('bash: a whitespace-only AUTONOMOUS_TEAM_REPO fails loudly (no config.json present)', () => {
    const root = makeBashRoot();
    const { out, status } = bashResolveRepo(root, { AUTONOMOUS_TEAM_REPO: '   ' });
    expect(status).not.toBe(0);
    expect(out).toBe('');
  });

  it('bash: a whitespace-only AUTONOMOUS_TEAM_REPO falls through to a well-formed config.json "repo"', () => {
    const root = makeBashRoot();
    mkdirSync(join(root, '.autonomous-team'), { recursive: true });
    writeFileSync(join(root, '.autonomous-team', 'config.json'), JSON.stringify({ repo: 'acme/widgets' }));
    const { out, status } = bashResolveRepo(root, { AUTONOMOUS_TEAM_REPO: '   ' });
    expect(status).toBe(0);
    expect(out).toBe('acme/widgets');
  });

  it('python: a whitespace-only AUTONOMOUS_TEAM_REPO fails loudly (no project.json anywhere)', () => {
    const root = makePythonRoot();
    const { status } = pythonResolveRepo(root, { AUTONOMOUS_TEAM_REPO: '   ' });
    expect(status).not.toBe(0);
  });

  it('bash and Python agree: a whitespace-only AUTONOMOUS_TEAM_REPO is never returned as the resolved slug', () => {
    const bashRoot = makeBashRoot();
    const pyRoot = makePythonRoot();
    const bashResult = bashResolveRepo(bashRoot, { AUTONOMOUS_TEAM_REPO: '   ' });
    const pyResult = pythonResolveRepo(pyRoot, { AUTONOMOUS_TEAM_REPO: '   ' });
    // Neither implementation may echo the literal whitespace back as if it
    // were a resolved slug — the pre-fix bug in both languages.
    expect(bashResult.out).not.toBe('   ');
    expect(pyResult.out).not.toBe('   ');
  });

  it('bash and Python agree: a well-formed AUTONOMOUS_TEAM_REPO wins for both', () => {
    const bashRoot = makeBashRoot();
    const pyRoot = makePythonRoot();
    const bashResult = bashResolveRepo(bashRoot, { AUTONOMOUS_TEAM_REPO: 'acme/widgets' });
    const pyResult = pythonResolveRepo(pyRoot, { AUTONOMOUS_TEAM_REPO: 'acme/widgets' });
    expect(bashResult.status).toBe(0);
    expect(pyResult.status).toBe(0);
    expect(bashResult.out).toBe('acme/widgets');
    expect(pyResult.out).toBe('acme/widgets');
  });
});
