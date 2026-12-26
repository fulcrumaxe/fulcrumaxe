# loop-bootstrap

Cold-start kit for deploying the autonomous development loop to a new project.

## What's included

| Directory | Contents | Installed to |
|---|---|---|
| `memories/` | Transferable memory files (tier:transferable) — cross-project agent behavior lessons | `$target/.claude/projects/-<name>-projects/memory/` |
| `scripts/` | Canonical orchestration scripts: spawn-agent.sh, pre-spawn-check.sh, post-agent-hook.sh, subagent-stop-hook.sh, lib/* | `$target/scripts/` |
| `agents/` | Role definitions for all 24 agent roles (executor, code-reviewer, etc.) | `$target/.claude/agents/` |
| `templates/` | Spawn prompt templates for each role | `$target/fx_engine/spawn_templates/` |

## Usage

```bash
bash loop-bootstrap/bootstrap.sh /path/to/target-repo

# Dry run (shows what would be installed, no writes)
bash loop-bootstrap/bootstrap.sh --dry-run /path/to/target-repo
```

## Target repo assumptions

- The target must be a git repository (`git rev-parse` must succeed).
- `$target/scripts/` will be created if absent.
- Before anything is written, the installer checks every path it would replace.
  A file that already exists with different content is a clash: the install
  stops with exit code 3 and the full list of paths, and writes nothing.
  `--dry-run` prints the same plan and clashes. `--adopt` lets the engine's
  files take over the clashing paths (your originals are saved under
  `.autonomous-team/adopted-originals/<run>/` first; each run saves to its own
  directory and never overwrites an earlier one, and the backup mirrors repo
  paths, so `cp -a .autonomous-team/adopted-originals/<run>/. .` puts that run's
  files back). A
  directory where the engine puts a file, or a file where it needs a directory,
  is always refused, even with `--adopt`.
- Ownership manifest: every file the install writes is recorded, with its
  sha256, in `.autonomous-team/engine-files.json` (merged files such as
  `CLAUDE.md`, `.gitignore` and `.claude/settings.json` are not owned and not
  listed). On an update: a recorded file you have not changed is replaced; a
  recorded file you HAVE changed is saved to `adopted-originals/`, listed as
  `changed-by-you`, and the engine's new copy installed (an edited agent file
  under `.claude/agents/` is left alone, as before); a file that is not
  recorded and differs from the engine's is refused (exit 3) unless `--adopt`.
  `bash scripts/uninstall-engine.sh --engine-root <engine checkout>` (preview;
  `--apply` to run) does not trust the manifest's own hashes, since a repo can
  carry one someone else wrote. It removes a file only when it is inside the
  engine's install folders (never `CLAUDE.md`, `.gitignore`, `.mcp.json`,
  `.claude/settings*.json`, the repo's own metadata folder or `.autonomous-team/`),
  the engine checkout has the source file and hash the manifest names, the
  installed file is that engine file (or differs only where the install rewrote
  the repo name), it is unchanged since install, and no directory above it is a
  symlink. It removes nothing without a valid manifest or an engine checkout.
  A script of your own that calls an engine file is not noticed. After a
  two-repository coldstart the backlog in `epics/` stays.
  The same run takes the engine's part out of the files the install merged
  into: the section between the markers in `CLAUDE.md` and `.gitignore` (when
  it is still what the engine wrote; your text stays byte for byte) and the
  hook entries the install added to `.claude/settings.json` (matched by exact
  command and matcher; the file keeps its indent and your other keys). The
  `requirements-fulcrumaxe.txt` sidecar goes when it still equals the engine's
  list. `.mcp.json` and `.autonomous-team/` are never touched. What was kept is
  listed with the reason, and for every `adopted-originals/<run>/` the report
  prints the `cp -a` that puts that run's files back. Exit codes: 0 applied,
  10 preview, 20 cannot proceed (`reason=` token), 2 usage.
- `bash scripts/fx-doctor.sh collisions [--engine-root <engine checkout>]` is a
  read-only check that never writes. It lists the paths where the engine's
  files would replace yours (from the engine's own `--dry-run` plan), installed
  files you have edited, links under the install folders (or standing in for a
  root file), and broken markers or invalid root files. Exit codes: 0 nothing
  found, 10 findings, 20 a check could not run (for instance no engine
  checkout), 2 usage.
- A missing or corrupt manifest is treated as no manifest. Then a repo counts
  as already installed (an update, not stopped) only when
  `.autonomous-team/engine-install.json` is valid JSON with a non-empty
  `engine_commit` and `CLAUDE.md` has the Team Lead start marker on a line of
  its own; even then every file that gets replaced is saved to
  `adopted-originals/` first. A corrupt manifest is kept in `adopted-originals/`
  when the run writes a fresh one.
- `$target/.claude/agents/` will be created if absent.
- `$target/fx_engine/spawn_templates/` will be created if absent.
- A minimal `$target/CLAUDE.md` is created only if one doesn't already exist.
- The memory destination path is derived from the target repo's basename:
  `/path/to/my-project` → `$target/.claude/projects/-path-to-my-project/memory/`

## Re-running (idempotent)

Running bootstrap.sh on an already-bootstrapped repo produces no diff. Files are
overwritten with identical content each time.

## Keeping it current

The files in this directory are snapshots. When the source files in `scripts/`,
`.claude/agents/`, `fx_engine/spawn_templates/`, or `scripts/memory-triage/` change,
re-copy them here. There is no automated sync — by design, the kit is a stable
snapshot, not a live mirror.

## Memory tier filter

Only memory files tagged `tier:transferable` are included. These are cross-project
lessons that apply to any autonomous loop deployment (agent isolation, concurrency,
archive protocol, etc.). Project-specific memories (`tier:project`) are excluded.

## Moving a layout 1 install to layout 2

`bootstrap.sh --repo OWNER/NAME --migrate-layout /path/to/repo` (or
`scripts/update-apply.sh --migrate-layout`, which previews first) installs the
layout 2 copy beside the old one, rewrites the hook commands, and moves the old
engine files that are still exactly what the install wrote and that the version
control tracks. Every file you edited stays where it is. Old script names the
engine owned keep working through small forwarding shims for the transition
window. The outcome, and everything left behind, is in
`.fulcrumaxe/engine/migration-report.md`. Layout 2 is stamped last, so a failure
leaves a working layout 1 install, and a second run does nothing. To undo, use
the commands in the report (restore from HEAD, remove `.fulcrumaxe`).
