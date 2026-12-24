# scripts/lib/project-key.sh -- source me, then:
#
#   FX_KEY="$(fx_project_key)" || exit 1
#
# The part of a shared name (/tmp, tmux, systemd) that belongs to this project.
# fx_engine/project_key.py decides it; there is one implementation.

_FX_PROJECT_KEY_PY="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../fx_engine/project_key.py"

fx_project_key() {
  python3 "$_FX_PROJECT_KEY_PY"
}

# This project's folder for pipes, locks, caches and logs (mode 0700, one per
# user). Fails with a sentence when the folder is not safely ours.
fx_runtime_dir() {
  python3 "$_FX_PROJECT_KEY_PY" dir
}
