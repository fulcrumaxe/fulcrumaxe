---
name: app-builder
description: Build a Forge workspace app (manifest, front end, optional backend) that the cloud will accept. Use before writing any file under apps/<name>/.
---

# App builder

Use this when asked to build, change or publish a workspace app. It exists so you build against the cloud's real API and not against memory.

## Before you write anything

1. Read `reference.md` in this folder, all of it. Every op, scope, error code and limit in it is generated from a stamped snapshot of the cloud's code.
2. Run `python3 scripts/sync-app-bridge-registry.py --check`. If it fails, the snapshot or the reference is stale or edited by hand: stop and report it. Do not build on a stale reference.
3. Check the stamp (`schemas/app-bridge/registry.stamp`) records the cloud commit you expect. A newer cloud may have added ops; re-sync with `--cloud <checkout> --commit <sha>` when you have one.

## How to work

- Start from the app's spec (`apps/<name>/app-spec.json`) if one exists; ask for the missing answers rather than guessing scopes.
- Request the fewest scopes. For each op you call, find its row in the op table and confirm the scope is in your manifest.
- Only call ops listed in the "Ops in the registry" table. The "design promises" list names ops that may not exist yet; do not call one marked as not in the op table.
- Validate `manifest.json` with `manifest_errors(doc)` from `fx_engine/app_manifest.py` (it returns one sentence per violation) and fix every one.
- Write the front end for the sandbox: separate script and style files, no inline code, no network from the page, every data call through the bridge.
- A backend goes in `server-dist/`, with its dependencies bundled and no install scripts.
- Handle every error code in the reference's error table. `version_not_approved` means reload; `rate_limited` means back off.

## Do not

- Do not copy a number, op or code from memory into code or docs; copy it from `reference.md`.
- Do not edit `reference.md`, `registry.json` or the stamp by hand. Edit `reference.src.md` and run `--render`, or re-sync from the cloud.
- Do not ask for or store a credential in an app. The app never holds one.
