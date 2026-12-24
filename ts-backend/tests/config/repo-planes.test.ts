/**
 * tests/config/repo-planes.test.ts
 *
 * Tests for resolveCodeRepo() / resolveDiscussionRepo() in src/config/repo.ts.
 *
 * Two properties. First, inertness: with neither "code_repo" nor
 * "discussion_repo" set in .autonomous-team/config.json — the state of every
 * tree today — both accessors must return exactly what resolveRepo() returns,
 * so introducing the vocabulary retargets no call site.
 *
 * Second, the asymmetry. resolveCodeRepo() throws when the project names no
 * repo, because nothing can be merged without one. resolveDiscussionRepo()
 * returns "": no Discussion plane is a legitimate answer.
 *
 * Every case runs against a throwaway tree pointed at by AF_REPO_ROOT. Nothing
 * here reads the live .autonomous-team tree.
 *
 * Run: bun test tests/config/repo-planes.test.ts
 */

import { describe, it, expect, afterEach } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  resolveRepo,
  resolveCodeRepo,
  resolveDiscussionRepo,
} from "../../src/config/repo.js";

const ORIGINAL_AF_REPO_ROOT = process.env["AF_REPO_ROOT"];
const ORIGINAL_GH_REPO = process.env["GH_REPO"];
const ORIGINAL_UNDERSCORE_REPO = process.env["_REPO"];

const created: string[] = [];

/** Point AF_REPO_ROOT at a fresh tree, optionally with a config.json. */
function fakeTree(config: Record<string, unknown> | null): void {
  const root = mkdtempSync(join(tmpdir(), "repo-planes-"));
  created.push(root);
  mkdirSync(join(root, ".autonomous-team"), { recursive: true });
  if (config !== null) {
    writeFileSync(
      join(root, ".autonomous-team", "config.json"),
      JSON.stringify(config),
    );
  }
  process.env["AF_REPO_ROOT"] = root;
  delete process.env["GH_REPO"];
  delete process.env["_REPO"];
}

function restore(name: string, value: string | undefined): void {
  if (value === undefined) delete process.env[name];
  else process.env[name] = value;
}

afterEach(() => {
  restore("AF_REPO_ROOT", ORIGINAL_AF_REPO_ROOT);
  restore("GH_REPO", ORIGINAL_GH_REPO);
  restore("_REPO", ORIGINAL_UNDERSCORE_REPO);
  for (const dir of created.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

describe("both keys absent — the accessors are inert", () => {
  it("agrees with resolveRepo() when config.json only has repo", () => {
    fakeTree({ repo: "owner/only" });
    expect(resolveCodeRepo()).toBe(resolveRepo());
    expect(resolveDiscussionRepo()).toBe(resolveRepo());
    expect(resolveCodeRepo()).toBe("owner/only");
  });
});

describe("AUTONOMOUS_TEAM_REPO is not a lever here", () => {
  // fx_engine/_repo.py treats AUTONOMOUS_TEAM_REPO as the highest-priority
  // override, so it is tempting to describe it as a system-wide revert. It is
  // not: this resolver has never read that variable at any precedence, and
  // config.json outranks the environment here anyway (frozen under D#1632).
  // Pinned executably so the claim cannot drift back into prose. The Python
  // half is fx_engine/tests/test_repo_planes.py's precedence section.

  it("ignores AUTONOMOUS_TEAM_REPO entirely", () => {
    const saved = process.env["AUTONOMOUS_TEAM_REPO"];
    try {
      fakeTree({ repo: "owner/private", code_repo: "owner/public" });
      process.env["AUTONOMOUS_TEAM_REPO"] = "owner/kill-switch";
      expect(resolveCodeRepo()).toBe("owner/public");
      expect(resolveDiscussionRepo()).toBe("owner/private");
      expect(resolveRepo()).toBe("owner/private");
    } finally {
      restore("AUTONOMOUS_TEAM_REPO", saved);
    }
  });

  it("ignores it even with nothing else configured", () => {
    const saved = process.env["AUTONOMOUS_TEAM_REPO"];
    try {
      fakeTree(null);
      process.env["AUTONOMOUS_TEAM_REPO"] = "owner/kill-switch";
      // Refused rather than taken from the env var.
      expect(() => resolveCodeRepo()).toThrow("No repository is set");
      expect(resolveDiscussionRepo()).toBe("");
    } finally {
      restore("AUTONOMOUS_TEAM_REPO", saved);
    }
  });
});

describe("keys present — the two planes separate", () => {
  it("code_repo wins for the code plane", () => {
    fakeTree({ repo: "owner/private", code_repo: "owner/public" });
    expect(resolveCodeRepo()).toBe("owner/public");
  });

  it("discussion_repo wins for the Discussion plane", () => {
    fakeTree({ repo: "owner/public", discussion_repo: "owner/private" });
    expect(resolveDiscussionRepo()).toBe("owner/private");
  });

  it("resolves one config to two different answers", () => {
    fakeTree({
      repo: "owner/legacy",
      code_repo: "owner/public",
      discussion_repo: "owner/private",
    });
    expect(resolveCodeRepo()).toBe("owner/public");
    expect(resolveDiscussionRepo()).toBe("owner/private");
  });
});

describe("the asymmetry: empty is a valid Discussion plane", () => {
  it("returns the empty string rather than throwing when nothing resolves", () => {
    fakeTree(null);
    expect(resolveDiscussionRepo()).toBe("");
  });

  it("takes neither plane from the environment", () => {
    fakeTree(null);
    process.env["GH_REPO"] = "owner/from-env";
    expect(resolveDiscussionRepo()).toBe("");
    expect(() => resolveCodeRepo()).toThrow("No repository is set");
  });
});

describe("unusable values mean 'not configured', not a crash", () => {
  it("ignores a non-string code_repo", () => {
    fakeTree({ repo: "owner/r", code_repo: 42 });
    expect(resolveCodeRepo()).toBe("owner/r");
  });

  it("ignores an empty-string discussion_repo", () => {
    fakeTree({ repo: "owner/r", discussion_repo: "" });
    expect(resolveDiscussionRepo()).toBe("owner/r");
  });

  it("refuses malformed JSON", () => {
    const root = mkdtempSync(join(tmpdir(), "repo-planes-bad-"));
    created.push(root);
    mkdirSync(join(root, ".autonomous-team"), { recursive: true });
    writeFileSync(join(root, ".autonomous-team", "config.json"), "{not json");
    process.env["AF_REPO_ROOT"] = root;
    delete process.env["GH_REPO"];
    delete process.env["_REPO"];
    expect(() => resolveDiscussionRepo()).toThrow("cannot be read");
    expect(() => resolveCodeRepo()).toThrow("cannot be read");
  });
});
