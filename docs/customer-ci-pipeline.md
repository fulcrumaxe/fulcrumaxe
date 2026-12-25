# The CI pipeline fulcrumaxe adds to a repo with no CI

If your repo has no GitHub Actions workflows when fulcrumaxe is installed, the
install adds one: `.github/workflows/fulcrumaxe-ci.yml`. It arrives in the
install pull request that you review and merge, like every other file in it.
Without a CI signal the merge gate has nothing to read, so a repo with no
workflows cannot merge engine pull requests.

If the repo already has any file under `.github/workflows/`, nothing is added
and your CI stays exactly as it is.

## What it runs

One job, named `fulcrumaxe-ci / test`. That name does not change.

- It runs on pull requests into any branch, so a pull request that targets
  another pull request's branch is checked too. It does not run on pushes, so
  each commit costs one run, not two. Editing a pull request's title or body
  starts a run whose job is skipped, so it costs no test minutes; changing the
  pull request's base branch does run the tests again.
- It checks out the pull request, sets up the toolchain, installs dependencies,
  and runs your test command. Node projects use `actions/setup-node` (version
  from `.nvmrc`, then `engines.node`, then the current LTS) and install with
  `npm ci`, `yarn install --frozen-lockfile` or `pnpm install --frozen-lockfile`
  to match your lockfile. Python projects use `actions/setup-python` and run
  `python3 -m pytest -q`. Go and Rust projects use the toolchain on the runner.
- The test command is the same one the merge gate runs, detected from your
  project (`tests.command` in `.autonomous-team/config.json`, a `package.json`
  `test` script, pytest config or `tests/test_*.py`, `Cargo.toml`, `go.mod`).
  If none is found, no workflow is written. A pipeline that ran nothing would
  always pass, so the install leaves CI out and says why.
- It has a read-only token (`contents: read`), no secrets, no
  `pull_request_target`, actions pinned to commit SHAs, `ubuntu-latest` only,
  and a 10 minute timeout. A newer push to the same pull request cancels the
  run still in progress.

Once the file is on the base branch of a pull request, the merge gate requires
`fulcrumaxe-ci / test` to be green. It reads that file from the base branch, so
a pull request cannot remove the requirement. If the check does not report, the
gate keeps waiting and names the likely causes: GitHub Actions disabled on the
repo, no Actions minutes left, or the workflow file missing on the pull
request's head.

A pull request that edits anything under `.github/workflows/` is refused by the
gate while the base has this file, because it could rewrite the job to pass.
See below for how to change or remove the file.

## What it costs

The pipeline runs on GitHub Actions and uses your repository's Actions minutes.
For a private repository these come out of your plan's included monthly minutes
(GitHub Free has a small allowance), and minutes beyond it are billed. Check
your current allowance on GitHub's billing page.

To estimate: take how long `install + test` takes on a clean machine, add about
half a minute for checkout and setup, and round up to a whole minute, because
GitHub bills each job in whole minutes. Multiply by the pull requests you
expect and by about 1.5 for the pushes that follow review. Dependency caching
(on when a lockfile exists) and cancel-on-new-push keep this down.

## Change the test command

The file is yours, and so is the change, but it is not a free edit. Edit the
`run:` lines in `.github/workflows/fulcrumaxe-ci.yml`, change
`timeout-minutes`, or add steps, and keep the job's `name:` as
`fulcrumaxe-ci / test`, because the merge gate looks for that name. Because the
gate refuses a pull request that edits workflows while the base has this file,
merge that pull request with `--force-no-ci` and a logged reason
(`bash scripts/merge-and-hook.sh --pr N --force-no-ci ...`), or merge it by
hand on GitHub. To change the command the merge gate runs as well, set
`tests.command` (and optionally `tests.install`) in
`.autonomous-team/config.json` as argument lists.

When the merge gate runs tests on your own computer, they are the pull
request's code, so it first removes keys and tokens from the environment, and
prints the names it removed:

- always (upper or lower case): names ending in `_TOKEN`, `_API_KEY`,
  `_SECRET`, `_SECRET_KEY`, `_ACCESS_KEY`, `_PASSWORD`, `_PASSWD`, `_PAT`,
  `_CREDENTIALS` or `_DSN`; names containing `DATABASE_URL`; `PGPASSWORD`,
  `REDIS_URL`, `POSTGRES_URL`, `MONGODB_URI` and `MYSQL_URL` (they could point
  to a real database);
- any variable, whatever its name, whose value is an address with a user and
  password in it (`scheme://user:password@host`), and any variable whose name a
  shell cannot hold (`a-b_TOKEN`);
- kept: public names (`NEXT_PUBLIC_*`, `VITE_*`, `REACT_APP_*`, `PUBLIC_*`,
  `EXPO_PUBLIC_*`, `NUXT_PUBLIC_*`, `GATSBY_*`, `*_PUBLIC_KEY`,
  `*_PUBLISHABLE_KEY`, `*_ANON_KEY`), `CACHE_KEY`, `SORT_KEY`,
  `PARTITION_KEY`, `IDEMPOTENCY_KEY`, `AWS_REGION`, `AWS_PROFILE`,
  `AWS_ENDPOINT_URL`, `AWS_CA_BUNDLE`, `*_BASE_URL`, `GH_REPO`;
- then removed: other `*_KEY` names, names starting with `ANTHROPIC_`,
  `OPENAI_`, `AWS_` or `GH_`, `SSH_AUTH_SOCK`, `BASH_ENV` and `ENV`.

If your tests really need one of these, list it by name:
`"tests": {"command": [...], "keep_env": ["TEST_DB_PASSWORD"]}`. The list is
read from the base branch, every run prints the names it kept, and a pull
request that changes the list has to be merged by a person. This is tidying up,
not a fence: the tests run as your user and could read the parent process's
environment, or files in your home folder.

## Two repositories (plans and code)

The gate reads `engine-install.json` and `tests` from what is pushed to the plans
repository's default branch; the installer's last line is the command that
commits what it wrote and pushes it (see "Two repositories" in the README). The plans repository's `tests` decides; the code repository may
repeat it but not differ; with none in the plans repository, the tests are
detected from the code repository.

## Turn it off

Delete the file in a pull request, and merge that pull request with
`--force-no-ci` and a logged reason, or by hand on GitHub. The pull request
that deletes it is itself held by the gate, because the base still has the
file. After it merges, the gate falls back to whatever checks your repo has,
or to its no-CI rule: set `{"ci": {"allow_no_ci": true}}` in
`.autonomous-team/config.json` if you accept merging with no CI signal.
Disabling the workflow in the Actions tab alone does not remove the
requirement, so delete the file.

Deleting the file leaves the repo with no workflows, so a later engine update
writes it again. To avoid that, replace it with a workflow of your own.

## The engine never edits it

The engine writes this file once, when the repo has no workflows. It never
edits, rewrites or deletes it afterwards, and engine updates skip it.
