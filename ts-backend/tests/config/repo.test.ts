/**
 * tests/config/repo.test.ts
 *
 * The repo slug comes from the project's own config.json and project.json and
 * from nowhere else: a slug from the environment or built into the engine can be
 * another repo's, and PRs would open there.
 *
 * Run: bun test tests/config/repo.test.ts
 */

import { describe, it, expect, afterEach } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { resolveRepo, resolveCodeRepo, repoOwner, repoName } from "../../src/config/repo.js";

const NAMES = ["AF_REPO_ROOT", "AUTONOMOUS_TEAM_REPO_ROOT", "GH_REPO", "_REPO"];
const ORIGINAL = NAMES.map((n) => [n, process.env[n]] as const);
const tmpDirs: string[] = [];

/** A project holding *files* under .autonomous-team/, with every env slug set. */
function project(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), "repo-config-"));
  tmpDirs.push(root);
  mkdirSync(join(root, ".autonomous-team"), { recursive: true });
  for (const [name, text] of Object.entries(files)) {
    writeFileSync(join(root, ".autonomous-team", name), text);
  }
  process.env["AF_REPO_ROOT"] = root;
  delete process.env["AUTONOMOUS_TEAM_REPO_ROOT"];
  process.env["GH_REPO"] = "env/gh-repo";
  process.env["_REPO"] = "env/underscore-repo";
  return root;
}

afterEach(() => {
  for (const [key, value] of ORIGINAL) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  while (tmpDirs.length) rmSync(tmpDirs.pop()!, { recursive: true, force: true });
});

describe("the slug comes from the project's files", () => {
  it("reads config.json, whatever the environment says", () => {
    project({ "config.json": JSON.stringify({ repo: "adopter/their-repo" }) });
    expect(resolveRepo()).toBe("adopter/their-repo");
    expect(repoOwner()).toBe("adopter");
    expect(repoName()).toBe("their-repo");
  });

  it("reads project.json when config.json has none", () => {
    project({
      "config.json": JSON.stringify({ repo: "  " }),
      "project.json": JSON.stringify({ repo: "adopter/from-project" }),
    });
    expect(resolveRepo()).toBe("adopter/from-project");
    expect(resolveCodeRepo()).toBe("adopter/from-project");
  });

  for (const [name, files] of [
    ["there is no file", {}],
    ["the field is empty", { "config.json": JSON.stringify({ repo: "" }) }],
    ["the field is not text", { "project.json": JSON.stringify({ repo: 7 }) }],
  ] as Array<[string, Record<string, string>]>) {
    it(`refuses and names both files when ${name}`, () => {
      const root = project(files);
      expect(() => resolveRepo()).toThrow(join(root, ".autonomous-team", "config.json"));
      expect(() => resolveCodeRepo()).toThrow(join(root, ".autonomous-team", "project.json"));
    });
  }

  for (const text of ["{not json", "[1]", "null"]) {
    it(`refuses a config.json holding ${text}, even with a good project.json`, () => {
      const root = project({ "config.json": text, "project.json": JSON.stringify({ repo: "a/b" }) });
      expect(() => resolveRepo()).toThrow(`${join(root, ".autonomous-team", "config.json")} cannot be read`);
    });
  }
});
