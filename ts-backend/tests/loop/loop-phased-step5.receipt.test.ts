/**
 * The TypeScript merge step, run from a scratch project that has a test command:
 * no merge without a test result for the exact head, one merge pinned to it with
 * one. The engine is copied into the project, as an install has it, and `gh` is a
 * stub that records its calls. The bash loops' twin is
 * tests/test_loop_merge_receipt.sh.
 */
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { writeReceipt } from "./gate1-receipt-fixture.js";

const ENGINE = resolve(dirname(new URL(import.meta.url).pathname), "..", "..", "..");
const HEAD = "abcdef0123456789abcdef0123456789abcdef01";
const OLD = "0123456789012345678901234567890123456789";
const MERGE_CALL = "pr " + "merge";

let tmp: string;
let proj: string;
let state: string;
let env: Record<string, string>;

function write(path: string, text: string, mode = 0o644): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
  chmodSync(path, mode);
}

function merges(): string[] {
  const log = join(tmp, "gh.log");
  if (!existsSync(log)) return [];
  return readFileSync(log, "utf-8").split("\n").filter((l) => l.startsWith(MERGE_CALL));
}

function mergeStep(): string {
  const step5 = join(proj, "ts-backend", "src", "loop", "loop-phased-step5.ts");
  const code = `const m = await import(${JSON.stringify(step5)}); console.log("rc=" + m.mergeGated(77, 842));`;
  const r = Bun.spawnSync([process.execPath, "-e", code], { cwd: proj, env });
  return r.stdout.toString() + r.stderr.toString();
}

beforeEach(() => {
  tmp = mkdtempSync(join(tmpdir(), "fx-receipt-"));
  proj = join(tmp, "project");
  state = join(tmp, "state");
  for (const part of ["scripts", "fx_engine", join("ts-backend", "src")]) {
    cpSync(join(ENGINE, part), join(proj, part), { recursive: true });
  }
  write(join(proj, ".autonomous-team", "config.json"), JSON.stringify({ repo: "acme/widget", tests: { command: ["true"] } }));
  for (const args of [["init", "-q"], ["add", "-A"], ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "p"]]) {
    expect(Bun.spawnSync(["git", "-C", proj, ...args]).exitCode).toBe(0);
  }
  const bin = join(tmp, "bin");
  write(join(bin, "gh"),
    `#!/bin/sh\necho "$*" >> "${join(tmp, "gh.log")}"\ncase "$*" in *headRefOid*) echo ${HEAD} ;; esac\nexit 0\n`, 0o755);
  env = { PATH: `${bin}:${process.env["PATH"]}`, HOME: tmp, AF_REPO_ROOT: proj, AUTONOMOUS_TEAM_STATE_DIR: state };
});

afterEach(() => rmSync(tmp, { recursive: true, force: true }));

describe("mergeGated needs a test result for the head", () => {
  it("makes no merge call without one and exactly one pinned call with it", () => {
    expect(mergeStep()).toContain("rc=6");
    writeReceipt(state, "acme/widget", 77, OLD);
    expect(mergeStep()).toContain("rc=6");
    writeReceipt(state, "acme/widget", 77, HEAD, { testedSha: OLD });
    expect(mergeStep()).toContain("rc=6");
    expect(merges()).toEqual([]);
    writeReceipt(state, "acme/widget", 77, HEAD);
    expect(mergeStep()).toContain("rc=0");
    expect(merges().length).toBe(1);
    expect(merges()[0]).toContain(`--match-head-commit ${HEAD}`);
  }, 60_000);

  it("never merges for real in a test run, whichever switch says so", () => {
    writeReceipt(state, "acme/widget", 77, HEAD);
    for (const flag of [{ STEP5_TEST_MODE: "1" }, { CI_STATUS_TEST_MODE: "1" }] as Record<string, string>[]) {
      const before = env;
      env = { ...before, ...flag };
      const out = mergeStep();
      expect(out).toContain("refusing real merge");
      expect(out).toContain("rc=1");
      env = before;
    }
    expect(merges()).toEqual([]);
  }, 60_000);

  it("takes no result from the environment, test mode or not", () => {
    writeReceipt(state, "acme/widget", 77, HEAD);
    const file = join(state, "gate1-receipts", "acme__widget", `77-${HEAD}.json`);
    Object.assign(env, {
      STEP5_TEST_MODE: "1",
      GATE1_RECEIPT_JSON_77: readFileSync(file, "utf-8"),
      GATE1_RECEIPT_HEAD_SHA_77: HEAD,
      GATE1_RECEIPT_PR_BODY_77: "Gate 1: PASS",
    });
    rmSync(join(state, "gate1-receipts"), { recursive: true });
    expect(mergeStep()).toContain("rc=6");
    expect(merges()).toEqual([]);
  }, 60_000);
});
