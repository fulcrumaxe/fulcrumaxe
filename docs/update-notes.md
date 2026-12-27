# Update notes

Things you may notice after updating an install.

## The local servers answer the dashboard

Only the dashboard may talk to them from a browser.

- `fx_engine/api.py` binds to `127.0.0.1` by default. Another `--host` needs
  `AF_API_AUTH_KEY`.
- A request with another `Origin` or `Host` gets 403. The answer names what was
  refused. Scripts and `curl` on this machine work as before.
- A tunnel or port mapping must keep the same port number at both ends.
- With `AF_API_AUTH_KEY` set and a non-loopback address, every path needs the
  key under that address, `/health` and `/dashboard` too.
- With a key set, `/ws` needs it in the `Authorization` header, which a browser
  cannot send. That was so before, and the dashboard's live updates do not use it.
- Another address for the message broker needs `--admin-token`. The dashboard's
  event server and the sandbox server stay on this machine.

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
