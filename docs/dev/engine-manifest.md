# Regenerating engine/manifest.json

This applies to the engine's own repository, the one with `engine/manifest.json` at its root.
Projects that only have the engine installed have no such file and nothing to regenerate.

If a diff touches anything under `scripts/`, `.claude/` or `hooks/`, the manifest is regenerated
in the same PR: `scripts/ci/engine-manifest-guard.py` runs inside the required CI check and a
stale manifest fails it.

**Never run `scripts/engine-sync/manifest.py generate` in place inside a worktree of the private
plane.** It hashes whatever tree the script file sits in, so it silently pins the manifest to the
private plane's file contents while looking like an ordinary run (exit 0, well-formed output).
`generate` refuses when it detects this (a populated `archive/` at the tree root, see
`detect_wrong_plane()` in `manifest.py`), but the refusal is a safety net, not the recipe.

Copy the script into a scratch tree taken from the code plane's `main`, and run it there with an
absolute path:

```bash
SC=$(mktemp -d)
git archive "$(bash scripts/lib/code-plane-pr.sh default-ref)" | tar -x -C "$SC"   # code-plane/<code_default_branch>
git show <pr-head-ref>:<edited/path> > "$SC/<edited/path>"
python3 "$SC/scripts/engine-sync/manifest.py" generate
# "$SC/engine/manifest.json" is the file to add to the PR
```

The result changes only the files the branch touched. If it reports others, stop and say so.
