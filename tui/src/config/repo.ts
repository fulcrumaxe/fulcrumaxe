/**
 * config/repo.ts — repo slug resolver for tui/.
 *
 * The slug comes from the project's own files and nowhere else:
 * .autonomous-team/config.json, then project.json ("repo"). There is no built-in
 * slug, no GH_REPO and no git remote; a project that names none is refused.
 *
 * A second copy of ts-backend/src/config/repo.ts, because the two packages have
 * no workspace link and tui compiles with tsc under `rootDir: "src"`.
 * tui/tests/config/repo.sync.test.ts imports both and checks that the same files
 * give the same answer, and that both refuse when there is none.
 */

import { existsSync, readFileSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

/** The project this engine folder belongs to, told by where this file is. */
function derivedRoot(): string {
  const engine = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..', '..');
  // <project>/.fulcrumaxe/engine: the project's files are two folders up.
  return basename(engine) === 'engine' && basename(dirname(engine)) === '.fulcrumaxe'
    ? dirname(dirname(engine))
    : engine;
}

function teamFile(name: string): string {
  const root = process.env['AUTONOMOUS_TEAM_REPO_ROOT'] || process.env['AF_REPO_ROOT'] || derivedRoot();
  return join(root, '.autonomous-team', name);
}

/** The file's object, null when there is no such file. */
function readTeamFile(path: string): Record<string, unknown> | null {
  if (!existsSync(path)) return null;
  try {
    const data: unknown = JSON.parse(readFileSync(path, 'utf8'));
    if (data !== null && typeof data === 'object' && !Array.isArray(data)) {
      return data as Record<string, unknown>;
    }
  } catch {
    // reported below, with the path
  }
  throw new Error(`Cannot tell which repository to use: ${path} cannot be read as a JSON object. Repair it.`);
}

/** A non-empty string under *key*, from config.json before project.json. */
function projectField(key: string): string | null {
  for (const name of ['config.json', 'project.json']) {
    const value = readTeamFile(teamFile(name))?.[key];
    if (typeof value === 'string' && value.trim()) return value;
  }
  return null;
}

/**
 * The repo that holds Discussions and Issues, or "" when the project names
 * none. Same order as ts-backend's resolveDiscussionRepo().
 */
export function resolveDiscussionRepo(): string {
  return projectField('discussion_repo') ?? projectField('repo') ?? '';
}

/**
 * The project's repo slug ("owner/name"). Throws when its files name none.
 * Empty and whitespace-only count as absent: `gh --repo ""` exits 0 and takes
 * the repo from the checkout's git remote.
 */
export function resolveRepo(): string {
  const repo = projectField('repo');
  if (repo) return repo;
  throw new Error(
    `No repository is set for this project: add "repo": "owner/name" to ${teamFile('config.json')} ` +
      `or ${teamFile('project.json')}.`
  );
}

/** Split helper: the "owner" half of a resolved (or supplied) repo slug. */
export function repoOwner(repo: string = resolveRepo()): string {
  return repo.split('/')[0] ?? '';
}

/** Split helper: the "name" half of a resolved (or supplied) repo slug. */
export function repoName(repo: string = resolveRepo()): string {
  return repo.split('/')[1] ?? '';
}
