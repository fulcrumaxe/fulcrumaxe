#!/usr/bin/env bash
# scripts/lib/preflight-project.sh — preflight for a project the engine was
# installed into. Source it, then call preflight_installed_project "$SCRIPT_DIR".
#
# The other preflight checks are about the engine's own repository. In an
# installed project (it has .autonomous-team/engine-install.json) preflight runs
# the project's declared tests instead and exits. Anywhere else it returns.

preflight_installed_project() {
    local scripts="$1" own tree rc=0 start=$SECONDS
    # shellcheck source=scripts/lib/project-root.sh
    source "$scripts/lib/project-root.sh"
    own="$(fx_own_project_root)"
    [ -f "$own/.autonomous-team/engine-install.json" ] || return 0

    # A builder runs this in a worktree of the project: test that tree.
    tree="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -z "$tree" ] || [ "$(_preflight_git_dir "$tree")" != "$(_preflight_git_dir "$own")" ]; then
        tree="$own"
    fi

    echo "=== Pre-flight (project tests) ==="
    # Two repositories: the copy of the code has no workflow files; tests may read them.
    local said kept
    if ! said="$(python3 -I "$scripts/lib/code_copy.py" "$own" --workflows "$tree")"; then
        printf '%s\n' "$said"
        echo "PRESUM: fail step=workflow-files exit=1 checks=0 duration=$((SECONDS-start))s"
        exit 1
    fi
    [ -z "$said" ] || printf '%s\n' "$said"
    # git status does not show a changed one, so the last line names it.
    kept="$(sed -n 's/^workflow files: kept: / workflow-kept=/p' <<<"$said")"
    AUTONOMOUS_TEAM_STATE_DIR="$(mktemp -d)" \
        timeout --kill-after=5s "${PREFLIGHT_PROJECT_TIMEOUT:-900}" \
        python3 "$scripts/lib/project_test_command.py" "$tree" run || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "[FAIL] the project's tests (exit $rc) in $tree"
        echo "PRESUM: fail step=project-tests exit=$rc checks=1 duration=$((SECONDS-start))s$kept"
        exit 1
    fi
    echo ""
    echo "=== All checks passed ==="
    echo "PRESUM: pass checks=1 duration=$((SECONDS-start))s$kept"
    exit 0
}

_preflight_git_dir() {
    local d
    d="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || return 0
    case "$d" in /*) ;; *) d="$1/$d" ;; esac
    readlink -f "$d"
}
