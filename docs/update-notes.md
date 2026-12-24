# Update notes

Things you may notice after updating an install.

## The repository comes from the project's own files

The TypeScript backend, the TUI and the Discussion cache take `"repo"` (and
`"discussion_repo"` for Discussions) from `.autonomous-team/config.json` or
`project.json` of the project, and from nowhere else. There is no built-in
repository any more.

If you set `GH_REPO`, `_REPO` or `AUTONOMOUS_TEAM_REPO` by hand for one of these
three, that no longer has an effect: write the slug into the project's file
instead. Without one you see a sentence saying so, and no Discussions are read.
The TUI also no longer reads the slug from the git remote.

The Python cache no longer reads `<state folder>/project.json` or the git
remote: a project that named its repository only there has to put it in its own
`config.json` or `project.json`.

The Discussion cache is filled again once after the update: entries without a
note of which repository they came from are not used.
