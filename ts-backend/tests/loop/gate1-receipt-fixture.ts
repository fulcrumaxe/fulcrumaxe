/**
 * Writes a Gate 1 receipt, in the shape gate1-receipt.sh writes it, where the merge
 * check looks for one. `testedSha` differs from `sha` for a receipt copied under
 * another commit's file name.
 */
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

export function writeReceipt(
  stateDir: string,
  repo: string,
  pr: number,
  sha: string,
  opts: { exitCode?: number; testedSha?: string } = {},
): void {
  const path = join(stateDir, "gate1-receipts", repo.replaceAll("/", "__"), `${pr}-${sha}.json`);
  const tested = opts.testedSha ?? sha;
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify({
    schema: 1,
    caller: {
      pr, repo, pr_head_sha: tested, tree_root: "/tmp/t", gate1_runner_copy: "/tmp/op/run-pr-tests.sh",
      gate1_containment: "NONE (same-uid)", containment_probes: {}, containment_verdict: "UNCONTAINED",
      env: {}, written_at: "2026-01-01T00:00:00Z", receipt_path: path,
    },
    head_reported: {
      routing: [], tests_run: [{ command: "npm test", exit_code: opts.exitCode ?? 0 }], partial: false,
      measured_tree: { path: "/tmp/t", head_sha: tested },
    },
  }));
}
