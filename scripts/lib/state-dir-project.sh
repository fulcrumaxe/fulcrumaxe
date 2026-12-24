# scripts/lib/state-dir-project.sh -- source before falling back to a state
# folder in the home folder. In a project install (<project>/.fulcrumaxe/engine)
# it sets AUTONOMOUS_TEAM_STATE_DIR from the project's project.json, or returns
# non-zero with what to do: the home folder is shared by every project on the
# computer. In any other tree it does nothing.
#
#   source "<this folder>/state-dir-project.sh" || exit 1

_FX_SDP_LIB="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# Asked in a subshell, so a layout 1 caller gets none of the resolver's variables.
if ( [[ -f "$_FX_SDP_LIB/project-root.sh" ]] && source "$_FX_SDP_LIB/project-root.sh" && fx_engine_installed ); then
  source "$_FX_SDP_LIB/state-dir.sh" || { unset _FX_SDP_LIB; return 1 2>/dev/null || exit 1; }
fi
unset _FX_SDP_LIB
