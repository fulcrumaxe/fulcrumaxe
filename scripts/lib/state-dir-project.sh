# scripts/lib/state-dir-project.sh -- source before falling back to a state
# folder in the home folder. In a project install (<project>/.fulcrumaxe/engine)
# it sets AUTONOMOUS_TEAM_STATE_DIR from the project's project.json, or returns
# non-zero with what to do: the home folder is shared by every project on the
# computer. In any other tree it does nothing.
#
#   source "<this folder>/state-dir-project.sh" || exit 1

case "$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." 2>/dev/null && pwd -P)" in
  */.fulcrumaxe/engine) source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/state-dir.sh" ;;  # fx-engine-owned: where the engine sits
esac
