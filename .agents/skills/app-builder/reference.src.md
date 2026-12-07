<!-- Source of reference.md. Edit this file, then run: python3 scripts/sync-app-bridge-registry.py --render
     Rule: no figure with a unit is typed here. Use a constant placeholder or a table placeholder (double braces, see the body); the registry
     (schemas/app-bridge/registry.json, read from the cloud's code) fills them in, and tests fail on a hand-typed figure. -->
# Forge app reference

What an engine agent needs to build a workspace app that the cloud will accept. Every table and figure below is generated
from `schemas/app-bridge/registry.json`, a stamped snapshot of the cloud's code. If something here disagrees with your memory
of the cloud, this file wins; if it disagrees with the cloud, run `python3 scripts/sync-app-bridge-registry.py --check --cloud <checkout>`
and re-sync.

## 1. What an app is

An app is a folder `apps/<name>/` in the user's repo: `manifest.json`, a front end (the manifest's `entry` is an HTML file; the
rest is static files), and optionally a backend under `server-dist/`. Publishing sends the repo, commit and path to the cloud,
which reads those files, validates them and stores a pending version. The cloud never installs or approves; the workspace owner does.

## 2. The manifest

`manifest.json` is checked against `schemas/app-manifest/app-manifest.schema.json` (vendored; validate with `fx_engine/app_manifest.py`).
Rules the schema holds: `manifest_version` is `1`; unknown fields are refused; `name` and `description` are plain text with no angle
brackets or control characters; `version` is three numeric parts; `entry` and the backend's `entry` are relative paths with no `..`, no
leading slash and no backslash; `scopes` are unique and come from the list in section 4; the backend's `runtime` is `node22`; its `egress`
holds exact lower-case host names (no wildcard, no port, no address literal). One rule a schema cannot hold: every name in
`egress_from_secret` must be a declared secret.

Bundle caps, enforced at publish: front end files total at most {{c:bundle.frontend}}; files under `server-dist/` total at most
{{c:bundle.backend}}; at most {{c:bundle.files}} in all; each file at most {{c:bundle.file}}. The entry must be a front end file.
Files under `server-dist/` need a `backend` block, and the backend's `entry` must be one of them. `manifest.json` is not a bundle file.
The version hash covers every file and the manifest, so any changed byte makes a new pending version that the owner must approve again.

Publish-time error codes: {{t:bundle_errors}}

## 3. The bridge API (front end to workspace)

The app runs in a sandboxed iframe and never holds a credential. It talks to the shell, and only the shell calls the server.

1. The app posts one `{ v, type: "hello" }` message to its parent, with `v` equal to {{c:bridge.protocol_version}} as a plain number.
2. The shell answers once with `{ v, theme }` and transfers one `MessagePort`. Use only that port from then on.
3. Each call over the port is exactly `{ v, id, op, args }`: `id` is a short non-empty string, `op` is a name from the table
   below, `args` is a plain object. Extra keys, non-JSON values, shared references and cycles are dropped silently.
4. Each reply is `{ v, id, ok: true, result }` or `{ v, id, ok: false, error: { code, message } }`, with `code` and `message` from the error table.

Limits: a message is at most {{c:bridge.message}} of JSON; a window may make {{c:bridge.window}}, and the excess is dropped without a reply;
an install may make {{c:bridge.install_day}}. After a `version_not_approved` the window is stale: reload it.

Path args (like `id`) are strings. Other args are only the names in the "other args" column; any other name is `invalid_request`.

### Ops in the registry

{{t:ops_table}}

An op of class `confirm` is never run by the server: the shell draws its own confirmation and makes the call only after the person agrees.
Apps cannot send it through the bridge as a plain call.

### Ops the design promises (check before you call them)

{{t:pending_ops}}

## 4. Permissions (scopes)

The owner approves scopes at install. A call needs: the scope approved AND the person's role allows the inner route AND the surface
is on AND the workspace is not paused. Each of these is re-checked on every call; nothing is cached. Ask for the fewest scopes you need.

{{t:scopes_table}}

`usage:read` maps to no op on purpose: spend and price figures are never offered to apps.

## 5. Errors

The code list an app can see (the shell reduces every server answer to one of these):

{{t:errors_table}}

## 6. Sandbox and CSP rules

- The app frame is sandboxed with `allow-scripts` only. Never `allow-same-origin`, `allow-forms` or `allow-popups`. Its origin is opaque, so its
  requests carry `Origin: null`: a backend must authenticate with a token, never by `Origin`.
- Each install has its own origin under the usercontent domain. Documents load only with a load ticket that lives {{c:ticket.ttl}}; sub-resources do not need one.
- The usercontent policy is below. In practice: scripts and styles must be separate files from your bundle (no inline script or style, no eval),
  images may be your files or `data:` URLs, and the page cannot open any connection (`connect-src 'none'`), frame anything, submit a form or open a plugin.
  All data goes through the bridge. Files are served with `nosniff`, so give files the right extension (the type comes from the path).

{{t:usercontent_csp}}


## 7. Identity-token verification

<!-- STATUS-PENDING-IDENTITY: remove this marker when identity.token is in the op table -->
`identity.token` and `backend.fetch` are not in the op table at the time of the snapshot (see the list above, which is generated). Build nothing that calls them
until they are listed. What the cloud has fixed for them, as design and not yet in its code:

- A tier A token is a compact JWS signed with EdDSA, verified against the cloud's published JWKS. It names the account, user, app, install, scopes and one audience.
  It lives at most {{c:design.identity_token_max_life}} and there is no refresh: ask the bridge for a new one.
- A backend call token is minted per call, lives {{c:design.backend_call_token_life}}, and has an audience bound to one install (`fx-app-backend:<install id>`).
  The runner writes the public keys to the file named by `$FX_APP_JWKS_FILE`; read that file, and make no network call to verify.
- A verifier must check signature, audience, expiry and key id, and reject any token that fails one of them.

## 8. Backends and the runner sandbox

A backend is plain Node 22 code shipped whole in `server-dist/`: nothing is installed on the machine, so bundle your dependencies, and have no install scripts.
The runner (capability `{{t:runner_capability}}`) runs it inside its sandbox with these hard ceilings (a job may lower them, never raise them):

- memory {{c:backend.memory}}, {{c:backend.tasks}}, CPU {{c:backend.cpu}}, disk {{c:backend.disk}};
- a start job (signed, names secrets but carries none) is at most {{c:backend.job}}; a secret value is at most {{c:backend.secret}};
- no inbound network; egress only to the hosts the manifest declares, by exact name, through the runner's proxy (private, link-local and metadata addresses are blocked);
- secret names may not shadow the process or platform: no `PATH`, `HOME`, `NODE_*`, `FX_*` and the like;
- calls reach the backend only through `backend.fetch`: a body of at most {{c:design.backend_request_body}}, a reply of at most {{c:design.backend_response_body}}, a timeout of
  {{c:design.backend_call_timeout}}, and no streaming;
- a crash loop stops the service ({{c:design.backend_restarts}}), as does {{c:design.backend_abuse}}.

Runner-side codes, for reading what the Machines app shows:

{{t:backend_codes}}

Use a database over HTTPS on port 443 (for example a serverless Postgres driver) and declare its host in `egress` or through `egress_from_secret`.

## 9. Checklist before you publish

1. Manifest validates and scopes are the fewest needed.
2. No inline script, no external URL in the page, every call goes through the bridge, every `op` is in the table above.
3. Every error code in section 5 is handled, `version_not_approved` by reloading, `rate_limited` by backing off.
4. Backend: bundle contains its dependencies, entry under `server-dist/`, hosts and secrets declared, token verified from `$FX_APP_JWKS_FILE`.
5. Run `python3 scripts/sync-app-bridge-registry.py --check`; if it says the registry is stale, re-read this file before you build.

## 10. Reviewer checklist

For whoever reads an app before it is published. The first three steps are commands; the rest need a person. The scope table is generated from the registry.

1. `python3 -m fx_engine.app_lint apps/<name>` exits 0: no call needs a scope the manifest lacks, and no listed scope goes unused. A clean lint is not proof: it reads names in the source text and only flags a name built at run time as `dynamic_call_unchecked`. The shell enforces the approved scopes at run time, so the lint is a review aid, never the gate. Open every `WARN` line the lint prints for `dynamic_call_unchecked` and read that call yourself.
2. `manifest_errors(doc)` and `validate_bundle(manifest, files)` from `fx_engine/app_manifest.py` and `fx_engine/app_bundle.py` accept the app. They give the cloud's verdict and its error code.
3. `python3 scripts/sync-app-bridge-registry.py --check` passes, so these rules are the cloud's current ones.
4. Each scope in the manifest has a reason a person can state. Check it against the table:

{{t:reviewer_scopes}}

5. Files stay inside the caps: front end at most {{c:bundle.frontend}}, `server-dist/` at most {{c:bundle.backend}}, at most {{c:bundle.files}}, each at most {{c:bundle.file}}. No install scripts, no `manifest.json` among the bundle files.
6. The page loads no outside script or style and makes no network call; data reaches it only through the bridge.
7. A backend declares every secret by name (upper case; the cloud refuses these when it builds the backend job, in any case: {{c:backend.reserved_names}}, and any name starting with {{c:backend.reserved_prefixes}}; generated from the cloud's `RESERVED_SECRET_NAME`), every egress host by exact name, and holds no credential in its files.
8. A change to scopes, entry or any file makes a new version the owner must approve again; say so in the review.
