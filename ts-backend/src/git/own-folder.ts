/**
 * What the engine may do in the person's own project folder: see
 * scripts/lib/own-folder.sh, which this mirrors. Only what git itself refuses
 * when something could be lost (a fast-forward); otherwise say what is in the way.
 */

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

/** Fetch the default branch and fast-forward to it. Call notOnDefault first. */
export async function fastForward(git: GitRun): Promise<{ ok: boolean; output: string }> {
  const want = await defaultBranch(git);
  let r = await git(["fetch", "origin", want]);
  if (r.exitCode === 0) {
    r = await git(["merge", "--ff-only", "--no-overwrite-ignore", "--no-autostash", `origin/${want}`]);
  }
  return { ok: r.exitCode === 0, output: `${r.stdout}${r.stderr}`.trim() };
}
