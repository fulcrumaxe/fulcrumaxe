/**
 * config/repo.ts — single source of truth for the GitHub repo slug that
 * ts-backend automation targets (gh CLI calls, GraphQL queries, PR/discussion
 * URLs).
 *
 * The slug comes from the project's own files and nowhere else: each key is
 * looked up in <project>/.autonomous-team/config.json, then project.json. No
 * environment variable, no built-in default, no git remote, and never the
 * engine's folder when the engine sits in <project>/.fulcrumaxe/engine. A slug
 * from anywhere else can be another repo's, and PRs would open there.
 *
 * A file that is there but cannot be read, or no slug at all, is an error that
 * names the file. Nothing is resolved at import: callers ask when they need it.
 */

import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

import { _internal, ENV_AF_REPO_ROOT, ENV_REPO_ROOT } from "./repo-root.js";

let derivedRoot: string | null = null;

// The overrides are read on every call; only the derived folder is kept.
function teamFile(name: string): string {
  const root =
    process.env[ENV_REPO_ROOT] ||
    process.env[ENV_AF_REPO_ROOT] ||
    (derivedRoot ??= _internal._deriveRepoRoot());
  return join(root, ".autonomous-team", name);
}

/** The file's object, null when there is no such file. */
function readTeamFile(path: string): Record<string, unknown> | null {
  if (!existsSync(path)) return null;
  try {
    const data: unknown = JSON.parse(readFileSync(path, "utf-8"));
    if (data !== null && typeof data === "object" && !Array.isArray(data)) {
      return data as Record<string, unknown>;
    }
  } catch {
    // reported below, with the path
  }
  throw new Error(`Cannot tell which repository to use: ${path} cannot be read as a JSON object. Repair it.`);
}

/**
 * A non-empty string under *key*. Empty and whitespace-only count as absent:
 * `gh --repo ""` exits 0 and takes the repo from the checkout's git remote.
 */
function projectField(key: string): string | null {
  for (const name of ["config.json", "project.json"]) {
    const value = readTeamFile(teamFile(name))?.[key];
    if (typeof value === "string" && value.trim()) return value;
  }
  return null;
}

/** The project's repo slug ("owner/name"). Throws when its files name none. */
export function resolveRepo(): string {
  const repo = projectField("repo");
  if (repo) return repo;
  throw new Error(
    `No repository is set for this project: add "repo": "owner/name" to ${teamFile("config.json")} ` +
      `or ${teamFile("project.json")}.`,
  );
}

/** Split helper: the "owner" half of a resolved (or supplied) repo slug. */
export function repoOwner(repo: string = resolveRepo()): string {
  return repo.split("/")[0] ?? "";
}

/** Split helper: the "name" half of a resolved (or supplied) repo slug. */
export function repoName(repo: string = resolveRepo()): string {
  return repo.split("/")[1] ?? "";
}

// Two names, one value: "code_repo" holds commits, PRs and CI,
// "discussion_repo" holds Discussions and Issues. With both absent the two
// accessors answer what resolveRepo() answers.

/** The repo that holds commits, PRs and CI. */
export function resolveCodeRepo(): string {
  return projectField("code_repo") ?? resolveRepo();
}

/**
 * The repo that holds Discussions and Issues, or "" when the project names
 * none. Empty is a valid answer: callers branch on it.
 */
export function resolveDiscussionRepo(): string {
  return projectField("discussion_repo") ?? projectField("repo") ?? "";
}
