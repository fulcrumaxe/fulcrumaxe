/** A project install takes its state folder from the project, never from the home folder. */
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { stateDir } from "../../src/config/state-paths.js";

let project: string;
let engine: string;
let saved: string | undefined;

beforeEach(() => {
  saved = process.env["AUTONOMOUS_TEAM_STATE_DIR"];
  delete process.env["AUTONOMOUS_TEAM_STATE_DIR"];
  project = mkdtempSync(join(tmpdir(), "fx-state-"));
  engine = join(project, ".fulcrumaxe", "engine");
  mkdirSync(engine, { recursive: true });
  mkdirSync(join(project, ".autonomous-team"));
  expect(Bun.spawnSync(["git", "-C", project, "init", "-q"]).exitCode).toBe(0);
});

afterEach(() => {
  if (saved !== undefined) process.env["AUTONOMOUS_TEAM_STATE_DIR"] = saved;
  rmSync(project, { recursive: true, force: true });
});

describe("stateDir in a project install", () => {
  it("is the folder the project names", () => {
    writeFileSync(join(project, ".autonomous-team", "project.json"), JSON.stringify({ state_dir: "~/.widget-state" }));
    expect(stateDir(engine)).toBe(join(homedir(), ".widget-state"));
  });

  it("throws when the project names none, or a relative one", () => {
    expect(() => stateDir(engine)).toThrow("no state folder for this project");
    writeFileSync(join(project, ".autonomous-team", "project.json"), JSON.stringify({ state_dir: "state" }));
    expect(() => stateDir(engine)).toThrow("no state folder for this project");
  });

  it("refuses a folder another project owns, named or set", () => {
    cpSync(join(import.meta.dir, "../../../fx_engine"), join(engine, "fx_engine"), { recursive: true });
    const theirs = join(project, "their-state");
    mkdirSync(theirs);
    writeFileSync(join(theirs, "owner-project"), `${tmpdir()}\n`);
    writeFileSync(join(project, ".autonomous-team", "project.json"), JSON.stringify({ state_dir: theirs }));
    expect(() => stateDir(engine)).toThrow("belongs to");
    process.env["AUTONOMOUS_TEAM_STATE_DIR"] = theirs;
    expect(() => stateDir(engine)).toThrow("belongs to");
  });

  it("keeps the home default for an engine at the project root, and the variable wins", () => {
    expect(stateDir(project)).toBe(join(homedir(), ".autonomous-forever-state"));
    process.env["AUTONOMOUS_TEAM_STATE_DIR"] = "/somewhere";
    expect(stateDir(engine)).toBe("/somewhere");
  });
});
