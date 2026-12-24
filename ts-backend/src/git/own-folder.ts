/**
 * What the engine may do in the person's own project folder: see
 * scripts/lib/own-folder.sh, which this mirrors. Only what git itself refuses
 * when something could be lost (a fast-forward); otherwise say what is in the way.
 */

// Keep in step with _fx_git in scripts/lib/project-root.sh.
const DISCOVERY_VARS = [
  "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX", "GIT_CEILING_DIRECTORIES",
  "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
  "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS", "GIT_SHALLOW_FILE",
  "GIT_GRAFT_FILE", "GIT_REPLACE_REF_BASE", "GIT_NO_REPLACE_OBJECTS",
];

/** A git command for `root` that no inherited GIT_DIR or the like can send elsewhere. */
export function cleanGit(root: string, args: string[]): string[] {
  const names = [
    ...DISCOVERY_VARS,
    ...Object.keys(process.env).filter((k) => /^GIT_CONFIG_(KEY|VALUE)_/.test(k)),
  ];
  return ["env", ...names.flatMap((n) => ["-u", n]), "git", "-C", root, ...args];
}

/** Runs one git command in the project folder. */
export type GitRun = (args: string[]) => Promise<{ exitCode: number; stdout: string; stderr: string }>;

/** The remote's default branch, else "main". */
export async function defaultBranch(git: GitRun): Promise<string> {
  const ref = await git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]);
  return (ref.exitCode === 0 && ref.stdout.trim().replace(/^origin\//, "")) || "main";
}

/** null when the folder is on the default branch, else one line saying what to do. */
export async function notOnDefault(git: GitRun): Promise<string | null> {
  const want = await defaultBranch(git);
  const have = (await git(["branch", "--show-current"])).stdout.trim();
  if (have === want) return null;
  const where = have ? `branch '${have}'` : "a detached HEAD";
  return (
    `the project folder is on ${where}, not '${want}'. Nothing was changed. ` +
    `To bring '${want}' up to date, save your work and run: git switch ${want} && git pull --ff-only`
  );
}

/**
 * Fetch the default branch and fast-forward to it. The branch is checked again
 * after the fetch, which can take long enough for somebody to switch.
 */
export async function fastForward(git: GitRun): Promise<{ ok: boolean; output: string }> {
  const want = await defaultBranch(git);
  let r = await git(["fetch", "origin", want]);
  if (r.exitCode === 0) {
    const elsewhere = await notOnDefault(git);
    if (elsewhere) return { ok: false, output: elsewhere };
    r = await git(["merge", "--ff-only", "--no-overwrite-ignore", "--no-autostash", `origin/${want}`]);
  }
  return { ok: r.exitCode === 0, output: `${r.stdout}${r.stderr}`.trim() };
}
