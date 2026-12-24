/**
 * Exercises the real query path (D#2380 Spec item 3): readQueueCountsAsync
 * is the exact function index.tsx calls, unmodified by this test — only
 * child_process.exec underneath it is mocked, so this asserts on the
 * composed command index.tsx would actually hand to `gh`, not on a helper
 * the production code doesn't call.
 */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

type ExecCallback = (error: Error | null, result: { stdout: string; stderr: string }) => void;

const execMock = vi.fn((_command: string, optionsOrCallback: unknown, maybeCallback?: unknown) => {
  const callback = (typeof optionsOrCallback === 'function' ? optionsOrCallback : maybeCallback) as ExecCallback;
  callback(null, {
    stdout: JSON.stringify({ data: { repository: { discussions: { nodes: [] } } } }),
    stderr: '',
  });
});

vi.mock('child_process', () => ({ exec: execMock }));

const { buildDiscussionsQueryCommand, readQueueCountsAsync } = await import('../src/discussionsQuery.js');

const ENV_KEYS = ['AUTONOMOUS_TEAM_REPO_ROOT', 'AF_REPO_ROOT', 'GH_REPO', '_REPO'] as const;
let savedEnv: Record<string, string | undefined>;
let scratchDirs: string[];

beforeEach(() => {
  savedEnv = {};
  for (const key of ENV_KEYS) savedEnv[key] = process.env[key];
  for (const key of ENV_KEYS) delete process.env[key];
  scratchDirs = [];
  execMock.mockClear();
});

afterEach(() => {
  for (const key of ENV_KEYS) {
    if (savedEnv[key] === undefined) delete process.env[key];
    else process.env[key] = savedEnv[key];
  }
  for (const dir of scratchDirs) rmSync(dir, { recursive: true, force: true });
});

function makeProject(repo?: string): void {
  const root = mkdtempSync(join(tmpdir(), 'discussions-query-test-'));
  scratchDirs.push(root);
  if (repo !== undefined) {
    mkdirSync(join(root, '.autonomous-team'), { recursive: true });
    writeFileSync(join(root, '.autonomous-team', 'config.json'), JSON.stringify({ repo }));
  }
  process.env['AF_REPO_ROOT'] = root;
}

describe('buildDiscussionsQueryCommand', () => {
  it('targets the given repo in both the --repo flag and the owner:/name: pair', () => {
    const cmd = buildDiscussionsQueryCommand('acme/widgets');
    expect(cmd).toContain('--repo acme/widgets');
    expect(cmd).toContain('owner:"acme"');
    expect(cmd).toContain('name:"widgets"');
  });
});

describe('readQueueCountsAsync — the real query path (BINDING, Spec item 1 and 3)', () => {
  it('composes the exec command from .autonomous-team/config.json, not a hardcoded slug', async () => {
    makeProject('configured/target');

    await readQueueCountsAsync();

    expect(execMock).toHaveBeenCalledTimes(1);
    const command = execMock.mock.calls[0]?.[0] as string;
    expect(command).toContain('--repo configured/target');
    expect(command).toContain('owner:"configured"');
    expect(command).toContain('name:"target"');
  });
});

describe('readQueueCountsAsync and a separate Discussion repository', () => {
  it('asks "discussion_repo", not "repo"', async () => {
    makeProject('configured/code');
    writeFileSync(
      join(process.env['AF_REPO_ROOT'] as string, '.autonomous-team', 'project.json'),
      JSON.stringify({ discussion_repo: 'configured/talk' }),
    );

    await readQueueCountsAsync();

    const command = execMock.mock.calls[0]?.[0] as string;
    expect(command).toContain('--repo configured/talk');
    expect(command).not.toContain('configured/code');
  });
});

describe('readQueueCountsAsync asks no repository when the project names none', () => {
  it.each([undefined, '', '   '])('repo %j: no gh call, no counts', async (repo) => {
    makeProject(repo);
    process.env['GH_REPO'] = 'environment/must-not-win';

    await expect(readQueueCountsAsync()).resolves.toBeNull();

    expect(execMock).not.toHaveBeenCalled();
  });
});
