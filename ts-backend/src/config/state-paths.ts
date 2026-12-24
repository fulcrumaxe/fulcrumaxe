/**
 * config/state-paths.ts — single source of truth for runtime-state file
 * paths, mirroring fx_engine/state_paths.py exactly (see D#1632 Spec PR-1,
 * item 2 — ts-backend had no equivalent SSOT before this file; ~17 call
 * sites each did their own `join(homedir(), ".<literal>", ...)` with the
 * AUTONOMOUS_TEAM_STATE_DIR override applied inconsistently).
 *
 * All mutable runtime state lives outside the repo tree so that git worktree
 * merges can never wipe it. Override the root directory via the
 * AUTONOMOUS_TEAM_STATE_DIR environment variable.
 *
 * FROZEN RULE: the DEFAULT_STATE_DIRNAME literal value stays the internal
 * directory name in tracked source. It is flipped to the public fork's name
 * ONLY by open-source/export.sh's substitution pass, over the exported copy
 * — never by hand-editing this file.
 */

import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join } from "node:path";
import { engineRoot } from "./repo-root.js";

export const DEFAULT_STATE_DIRNAME = ".autonomous-forever-state";

/**
 * The project this engine is installed in (<project>/.fulcrumaxe/engine), its
 * main checkout; null for any other tree. Mirrors fx_engine/state_dir_config.py.
 */
export function installedProject(engine: string): string | null {
  if (basename(engine) !== "engine" || basename(dirname(engine)) !== ".fulcrumaxe") return null;
  const project = dirname(dirname(engine));
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")));
  const git = spawnSync("git", ["-C", project, "rev-parse", "--path-format=absolute", "--git-common-dir"], {
    encoding: "utf8",
    env,
  });
  const common = git.status === 0 ? git.stdout.trim() : "";
  return basename(common) === ".git" ? dirname(common) : project;
}

const owned = new Set<string>();

/**
 * Throws when a project install is pointed at another project's state folder.
 * The rules live in one place, fx_engine/state_owner.py.
 */
function assertOwn(engine: string, dir: string): string {
  const script = join(engine, "fx_engine", "state_owner.py");
  if (owned.has(`${engine}\0${dir}`) || !existsSync(script) || installedProject(engine) === null) return dir;
  const check = spawnSync("python3", [script, "check", dir], { encoding: "utf8" });
  if (check.status !== 0) throw new Error(check.stderr?.trim() || `cannot tell whose state folder ${dir} is`);
  owned.add(`${engine}\0${dir}`);
  return dir;
}

/**
 * Root directory for all runtime state. Override via AUTONOMOUS_TEAM_STATE_DIR.
 * In a project install there is no home-folder default: only the folder the
 * project's project.json names, else this throws; and neither it nor the
 * override may be another project's.
 */
export function stateDir(engine: string = engineRoot()): string {
  const set = process.env["AUTONOMOUS_TEAM_STATE_DIR"];
  if (set !== undefined) return set === "" ? set : assertOwn(engine, set);
  const project = installedProject(engine);
  if (project === null) return join(homedir(), DEFAULT_STATE_DIRNAME);
  const config = join(project, ".autonomous-team", "project.json");
  let named: unknown;
  try {
    named = (JSON.parse(readFileSync(config, "utf8")) as { state_dir?: unknown }).state_dir;
  } catch {
    named = undefined;
  }
  const dir = typeof named === "string" ? named.replace(/^~(?=\/|$)/, homedir()) : "";
  if (isAbsolute(dir)) return assertOwn(engine, dir);
  throw new Error(
    `no state folder for this project: add "state_dir" (an absolute path) to ${config}, or run coldstart, or set AUTONOMOUS_TEAM_STATE_DIR`,
  );
}

/** DuckDB metrics store (stats_writer / stats_reader / stats-*.ts RPC modules). */
export function statsDb(): string {
  return join(stateDir(), "stats.duckdb");
}

/** SQLite key-value store (db.py / SqliteBlackboard equivalents). */
export function stateDb(): string {
  return join(stateDir(), "state.db");
}

/** Append-only audit log (audit_trail.py equivalent). */
export function auditJsonl(): string {
  return join(stateDir(), "audit.jsonl");
}

/** File-backed blackboard directory (blackboard.py Blackboard class equivalent). */
export function blackboardDir(): string {
  return join(stateDir(), "blackboard");
}

/** Circuit-breaker transition history log (circuit_breaker.py _history_file() equivalent). */
export function circuitBreakerHistory(): string {
  return join(stateDir(), "circuit-breaker-history.jsonl");
}
