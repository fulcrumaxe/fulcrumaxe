# A private repository mirroring a public one

For a project whose code is public while its planning and a few private files
are not. There are two repositories:

- the **public** one (the "code plane"): product code, pull requests, reviews, CI;
- the **private** one: discussions, issues, and a `main` that is always the
  public tree plus a short list of private files (the "overlay").

This is off unless the project asks for it. A `code_repo` alone does not switch
it on: two repositories with unrelated trees are also a setup.

## What a project sets

In `.autonomous-team/config.json` of the private checkout:

```json
{
  "repo": "example/app-private",
  "code_repo": "example/app",
  "plane_mirror": true,
  "pr_plane_default": "code",
  "plane_mirror_scan_hook": "scripts/private/scan-private-data.sh",
  "plane_mirror_sync_hook": "scripts/private/rebuild-lists.sh"
}
```

`code_repo` goes into `.autonomous-team/project.json` as well.

| key | meaning |
|---|---|
| `repo` (or `discussion_repo`) | the private repository; it must not be `code_repo` |
| `code_repo` | the public repository |
| `plane_mirror` | `true` (not `"true"`) switches all of this on |
| `pr_plane_default` | `"code"` (or unset): a pull request number given to the merge script means the public repository |
| `code_default_branch` | the public default branch, `main` when unset |
| `plane_mirror_host` | the host pushes may go to, `github.com` when unset |
| `plane_mirror_scan_hook` | optional: the project's own scan of what is about to be published |
| `plane_mirror_sync_hook` | optional: rebuilds private files made from public ones during a sync |

The git remotes are `origin` (private) and `code-plane` (public).

## The overlay list

`scripts/ci/publish-denylist.local`, one entry per line: a path, a tab, who
decided it. A path ending in `/` covers a folder.

```
.autonomous-team/	team
docs/private/	team
scripts/private/	team
```

Nothing on the list is pushed to the public repository **through this tool**. A
plain `git push` to that remote checks nothing: do not push there by hand. A
missing, empty or malformed list refuses; it is never read as "nothing is
private".

Put on it:

- **the scan hook and everything it loads.** The hook has to be private, and a
  commit that changes the hook itself is refused.
- every file whose content must not appear in the public repository.

## Publishing a change

```
bash scripts/lib/code-plane-pr.sh open --branch <name> --title "<title>" \
  --body-file <file> --base-ref <sha> <repo-path>[=<local-file>] ...
```

`--base-ref` is the public commit the files were started from (`extract` prints
it); `--no-base-gap` says they were started from the current tip. `open` scans
the title, message and body, builds one commit on the public default branch,
pushes it and opens the pull request. Run it again with `--force` for a fix.

Work that builds on an open pull request: add `--stack-on <its-branch>`. After
that parent is squash-merged: `open --force --rebase-onto-main --base-ref <the
parent's old tip>` with the same files.

A rebuild is refused (exit 8) if it would take back what the public branch
gained or removed since the last build: add the change to your file, or pass
`--allow-revert <path>` if you mean it.

## What is checked before a push

Only what the commit adds: paths on the overlay list, a copy of a private file's
content, the identifier rules of `open-source/IDENTIFIER-RULES.txt`, conflict
markers and the project's own scan, over the added lines, the file names, the
commit header and message and the branch name. A check that is missing or cannot
run refuses.

What these checks cannot do:

- A copy of a private file with one changed byte is not recognised as a copy,
  and neither is a title or body that holds part of one: only a whole file is.
  Only the project's own scan can catch the rest.
- Private files that are not committed are not compared.
- A letter with a mark can be written as one character ("ü") or as the plain
  letter followed by a separate mark ("u" and then U+0308). The two look the
  same and are different bytes. A rule has to allow both: write it with an
  alternative for each, the second one typed as the two characters.
- Deleting a private file that was published by mistake does not remove it from
  the public repository's history.
- Secrets are the business of the public repository's CI, and its scan runs
  after the push: a secret it finds is already public and has to be replaced.

## The scan hook

Run as `bash <hook> --commit <sha> --base <sha>` or `bash <hook> --text
<label>=<file> ...`, without `GH_TOKEN` or `GITHUB_TOKEN` in its environment,
with a time limit (`PLANE_SCAN_HOOK_TIMEOUT` seconds, 300). Exit 0 passes; lines
starting `WARNING: ` are shown.

## Merging a private pull request by your own step

`merge-and-hook.sh --pr N --plane discussion --check-only` runs every gate and
merges nothing. It prints one JSON line and exits 0 only when `"ok"` is true:

```json
{"repo": "owner/private", "pr": 7, "head_sha": "...", "base": "main", "plane": "discussion",
 "ok": true, "force_flags": [], "reason": "", "gates": {"overlay_only": "passed", "ci": "passed", "...": "..."}}
```

A gate reads `passed`, `overridden`, `refused` (it ended the run), `not needed`
or `not run`. A script of your own that merges after this should name the gates
it needs, ask that each one says `passed` (`security_review` may also say
`not needed`), and merge `head_sha` only (`gh pr merge --match-head-commit`).

Read the answer from the last line of the output only; anything before it does
not count.

A check writes nothing. With `cloud_bridge.operate` on, the cloud is only asked
by a real merge, so `ok` is false and `reason` says so.

## Not included

`open` does not close and reopen a pull request when no CI run appears for it.
If that happens, close and reopen it by hand.
