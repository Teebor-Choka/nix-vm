# agent-bridge-lib.sh — pure decision helpers for the SSH-agent relay lifecycle.
#
# Factored out of the `nix-vm` script (modules/microvms/default.nix) so the staleness
# logic is unit-testable without a running hypervisor — see tests/agent-bridge-suite.sh.
# Inlined into nix-vm at build time via `builtins.readFile`; sourced directly by the test.
# Function definitions only — no side effects at source time.

# _agent_bridge_decide <pid_file> <target_file> <current_sock>
#   Decide what to do about the shared SSH-agent relay given its recorded state and the host
#   agent socket this launch would bridge to. Prints exactly one of:
#     start    no live relay recorded — spawn one.
#     reuse    a live relay already bridges the current socket — leave it be.
#     restart  a live relay exists but targets a DIFFERENT socket. This is the stale-socket
#              bug: the macOS launchd agent socket rotates across login sessions, so a relay
#              from an earlier session keeps holding the port while dialing a vanished socket.
#              A live pid alone is NOT proof the relay is usable — the target must match too.
_agent_bridge_decide() {
  local pid_file=${1:-} target_file=${2:-} current=${3:-}
  local pid recorded
  pid=$(cat "$pid_file" 2>/dev/null || true)
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
    echo start
    return 0
  fi
  recorded=$(cat "$target_file" 2>/dev/null || true)
  if [ "$recorded" = "$current" ]; then
    echo reuse
  else
    echo restart
  fi
}

# _agent_bridge_target_alive <target_file>
#   True (0) when the socket the relay was last started against still exists. `vm doctor`
#   uses this to catch a relay left dialing a vanished socket: the bound TCP port still
#   LISTENs, so a port probe alone reports it healthy while the guest can reach nothing.
_agent_bridge_target_alive() {
  local target
  target=$(cat "${1:-}" 2>/dev/null || true)
  [ -n "$target" ] && [ -S "$target" ]
}

# _agent_relay_run <port> <agent_sock>
#   Darwin/vfkit relay loop; run it in the background: `_agent_relay_run "$port" "$SSH_AUTH_SOCK" &`.
#   Serves the host agent on the vmnet gateway (TCP <gateway>:<port>). The gateway only exists once a
#   guest runs and its address moves (vmnet 192.168.64.x <-> 65.x), so socat is restarted whenever
#   `_vfkit_gateway` (defined by the caller) stops matching the address it is bound to. Without this
#   a relay stays bound to a vanished address and the guest gets no agent.
#   Detaches its own stdio: a caller that pipes `nix-vm` (| tail) must not wait on the relay.
_agent_relay_run() {
  local port=${1:?} sock=${2:?} gw s
  exec </dev/null >/dev/null 2>&1
  while :; do
    gw=$(_vfkit_gateway) || { sleep 2; continue; }
    socat TCP-LISTEN:"$port",fork,bind="$gw",reuseaddr UNIX-CONNECT:"$sock" &
    s=$!
    while kill -0 "$s" 2>/dev/null && [ "$(_vfkit_gateway 2>/dev/null)" = "$gw" ]; do
      sleep "${AGENT_RELAY_POLL:-3}"
    done
    # `|| true`: nix-vm runs under set -e, and wait on a SIGTERM'd child returns 143.
    kill "$s" 2>/dev/null || true; wait "$s" 2>/dev/null || true
    sleep 1
  done
}

# _agent_relay_kill <pid_file>
#   Stop the relay recorded in <pid_file>: the socat child first (while its loop still lives, so it
#   cannot respawn), then the loop. `vm doctor` calls this before it drops the pidfile, or the old
#   loop keeps the port while dialing a dead socket and the new relay can never bind.
_agent_relay_kill() {
  local pid
  pid=$(cat "${1:-}" 2>/dev/null || true)
  [ -n "$pid" ] || return 0
  # Children via ps, not pkill -P: darwin's nixpkgs procps (the build sandbox) has no pkill.
  local c
  for c in $(_agent_relay_children "$pid"); do kill "$c" 2>/dev/null || true; done
  kill "$pid" 2>/dev/null || true
}

# _agent_relay_children <pid>   print the direct child pids of <pid>
_agent_relay_children() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v p="${1:?}" '$2 == p { print $1 }'
}
