/**
 * A project whose files name no repository, or cannot be read: the two steps
 * that need the slug are skipped with one line each, and the hook goes on.
 */
import { afterEach, describe, expect, it, spyOn } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parseArgs, runPostAgentHook, StepTracker } from "../../src/spawn/post-agent-hook.js";

const KEYS = ["AUTONOMOUS_TEAM_REPO_ROOT", "AF_REPO_ROOT", "AUTONOMOUS_TEAM_STATE_DIR"] as const;
const saved = Object.fromEntries(KEYS.map((k) => [k, process.env[k]]));
let tmp = "";

afterEach(() => {
  for (const k of KEYS) {
    if (saved[k] === undefined) delete process.env[k];
    else process.env[k] = saved[k];
  }
  rmSync(tmp, { recursive: true, force: true });
});

describe("post-agent hook without a usable repository", () => {
  for (const [name, config] of [
    ["names no repository", "{}"],
    ["has a broken config.json", "{ not json"],
  ] as const) {
    it(`skips the two steps and runs on when the project ${name}`, async () => {
      tmp = mkdtempSync(join(tmpdir(), "fx-pah-norepo-"));
      mkdirSync(join(tmp, ".autonomous-team"));
      writeFileSync(join(tmp, ".autonomous-team", "config.json"), config);
      process.env["AUTONOMOUS_TEAM_REPO_ROOT"] = tmp;
      process.env["AUTONOMOUS_TEAM_STATE_DIR"] = join(tmp, "state");
      delete process.env["AF_REPO_ROOT"]; // the hook's own scripts stay the engine's

      // Everything that reaches outside is marked as done already.
      const tracker = new StepTracker();
      for (const step of [
        "agent_feed", "team_substrate", "budget", "circuit_breaker", "kpi", "audit",
        "role_verdict_metric", "complete_run", "training_mine", "cost_summary",
        "post_agent_cleanup", "worktree_registry", "self_observe_check", "scope_drift_check",
        "anomaly_check", "reap_worktrees", "team_log", "branch_contamination_recovery",
      ]) {
        tracker.mark(step);
      }

      const err = spyOn(process.stderr, "write").mockImplementation(() => true);
      let said = "";
      try {
        await runPostAgentHook(
          parseArgs(["--role", "executor", "--verdict", "done", "--event-id", "no-repo-test"]),
          tracker,
        );
        said = err.mock.calls.map((c) => String(c[0])).join("");
      } finally {
        err.mockRestore();
      }

      expect(said).toContain("verdict-overturn skipped:");
      expect(said).toContain("pr-artifacts skipped:");
      // "memory" comes after both.
      expect(tracker.has("memory")).toBe(true);
    });
  }
});
