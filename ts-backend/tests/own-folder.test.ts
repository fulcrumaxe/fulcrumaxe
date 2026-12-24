/**
 * The project folder is the person's: ts-backend/src/git/own-folder.ts only
 * fast-forwards the default branch. Throwaway repositories only.
 */
import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanGit, fastForward, notOnDefault, type GitRun } from "../src/git/own-folder.js";

let work = "";
let origin = "";
let folder = "";

function run(cmd: string[]) {
  const r = spawnSync(cmd[0]!, cmd.slice(1), {
    encoding: "utf8",
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: "T", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "T", GIT_COMMITTER_EMAIL: "t@t",
    },
  });
  return { exitCode: r.status ?? 1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}
const g = (dir: string, ...a: string[]) => run(["git", "-C", dir, ...a]);
const git: GitRun = async (a) => run(cleanGit(folder, a));

function commit(dir: string, name: string, text: string) {
  writeFileSync(join(dir, name), text);
  g(dir, "add", "-f", name);
  g(dir, "commit", "-qm", name);
}
const state = () =>
  g(folder, "rev-parse", "HEAD").stdout + g(folder, "branch", "--show-current").stdout +
  g(folder, "status", "--porcelain", "--ignored").stdout + g(folder, "stash", "list").stdout;

beforeEach(() => {
  work = mkdtempSync(join(tmpdir(), "own-folder-"));
  origin = join(work, "origin");
  folder = join(work, "project");
  run(["git", "init", "-q", "-b", "main", origin]);
  commit(origin, "file.txt", "one\n");
  run(["git", "clone", "-q", origin, folder]);
  commit(origin, "upstream.txt", "new\n");
});
afterEach(() => rmSync(work, { recursive: true, force: true }));

describe("own folder", () => {
  it("fast-forwards a default branch that is only behind", async () => {
    expect(await notOnDefault(git)).toBeNull();
    expect((await fastForward(git)).ok).toBe(true);
    expect(readFileSync(join(folder, "upstream.txt"), "utf8")).toBe("new\n");
  });

  it("leaves a feature branch and a rebase in progress alone", async () => {
    g(folder, "switch", "-qc", "mine");
    let before = state();
    expect(await notOnDefault(git)).toContain("branch 'mine'");
    expect((await fastForward(git)).ok).toBe(false);
    expect(state()).toBe(before);

    g(folder, "switch", "-q", "main");
    commit(folder, "file.txt", "mine\n");
    commit(origin, "file.txt", "theirs\n");
    g(folder, "fetch", "-q", "origin");
    expect(g(folder, "rebase", "origin/main").exitCode).not.toBe(0);
    before = state();
    expect(await notOnDefault(git)).toContain("detached HEAD");
    expect((await fastForward(git)).ok).toBe(false);
    expect(state()).toBe(before);
  });

  it("does not replace an ignored file", async () => {
    writeFileSync(join(folder, ".git", "info", "exclude"), ".env\n");
    writeFileSync(join(folder, ".env"), "SECRET\n");
    commit(origin, ".env", "upstream\n");
    expect((await fastForward(git)).ok).toBe(false);
    expect(readFileSync(join(folder, ".env"), "utf8")).toBe("SECRET\n");
  });

  it("does not stash for a person who has merge.autostash set", async () => {
    g(folder, "config", "merge.autostash", "true");
    commit(origin, "file.txt", "upstream\n");
    writeFileSync(join(folder, "file.txt"), "my edit\n");
    const before = state();
    expect((await fastForward(git)).ok).toBe(false);
    expect(state()).toBe(before);
    expect(readFileSync(join(folder, "file.txt"), "utf8")).toBe("my edit\n");
  });

  it("is not sent elsewhere by GIT_DIR", async () => {
    g(folder, "switch", "-qc", "mine");
    process.env["GIT_DIR"] = join(origin, ".git");
    try {
      expect(await notOnDefault(git)).toContain("branch 'mine'");
    } finally {
      delete process.env["GIT_DIR"];
    }
  });
});
