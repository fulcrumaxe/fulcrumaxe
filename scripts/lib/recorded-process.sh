# scripts/lib/recorded-process.sh -- source me.
#
# Stop only a process this project started. A port is no proof: another project's
# server may hold it. So a pid is recorded together with its start time, and it
# is signalled only while both still match (Linux /proc; elsewhere nothing matches
# and nothing is stopped).

fx_start_time() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }

# fx_record_process <file> <pid>
fx_record_process() { echo "$2 $(fx_start_time "$2")" > "$1"; }

# fx_stop_recorded <file>: stop that process, say what was done, forget the record.
fx_stop_recorded() {
  local file="$1" pid="" start=""
  [[ -f "$file" ]] || return 0
  read -r pid start < "$file" || true
  rm -f "$file"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || return 0
  if [[ -z "$start" || "$(fx_start_time "$pid")" != "$start" ]]; then
    echo "PID $pid is not provably the process recorded in $file; left it running" >&2
    return 0
  fi
  echo "stopping PID $pid, recorded in $file" >&2
  kill "$pid" 2>/dev/null || true
  sleep 1
  if [[ "$(fx_start_time "$pid")" == "$start" ]]; then
    kill -9 "$pid" 2>/dev/null || true
  fi
}

# fx_port_busy <port>: does anything on this computer answer there?
fx_port_busy() {
  python3 -c 'import socket, sys; sys.exit(socket.socket().connect_ex(("127.0.0.1", int(sys.argv[1]))) != 0)' "$1"
}

# fx_port_hint <port>
fx_port_hint() {
  echo "port $1 is in use by a process this project did not record (another project's, perhaps), so it was left running. See it with: lsof -i tcp:$1 -- stop it yourself, or set AF_ASGI_PORT to another port."
}
