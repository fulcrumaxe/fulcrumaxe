# shellcheck shell=bash
# scripts/lib/engine-identity.sh — the engine's own repositories. Source me.
#
# The one place shell code may take them from. The installer rewrites the
# engine's address to the project's everywhere else in an installed tree; this
# file is on loop-bootstrap/engine-identity-allowlist.txt, so it stays as written.
# Without that every project takes itself for the engine.
# Lower case. Never read from the environment.
FX_ENGINE_REPOS=("fulcrumaxe/fulcrumaxe" "autonomous-agent-7/fulcrumaxe")
