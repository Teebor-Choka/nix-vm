#!/usr/bin/env bash
# Unit tests for the SSH-agent relay lifecycle decision (agent-bridge-lib.sh) — no VM needed.
# Also covers the relay loop (_agent_relay_run, needs socat + a loopback port).
# Reproduces the stale-socket bug: a live relay pid pointing at a rotated-away host agent
# socket must be RESTARTED, not reused. Pure filesystem + this process's own pid; runs in the
# Nix build sandbox.
#
# Usage: agent-bridge-suite.sh <path-to-agent-bridge-lib.sh>
set -uo pipefail
lib=${1:?usage: agent-bridge-suite.sh <agent-bridge-lib.sh>}
# shellcheck source=/dev/null
. "$lib"

pass=0; fail=0
check() { # <label> <want> <got>
  if [ "$2" = "$3" ]; then echo "✓ $1"; pass=$((pass+1))
  else echo "✗ $1 (want '$2', got '$3')"; fail=$((fail+1)); fi
}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
pid_file="$tmp/agent-bridge.pid"
target_file="$tmp/agent-bridge.target"
sock_a="$tmp/a.sock"
sock_b="$tmp/b.sock"

# A definitely-dead pid: spawn a child, capture its pid, reap it — the number is now free.
true & dead=$!; wait "$dead" 2>/dev/null || true
live=$$   # this test process is guaranteed alive

# 1) No relay recorded → start.
rm -f "$pid_file" "$target_file"
check "no relay recorded → start" start "$(_agent_bridge_decide "$pid_file" "$target_file" "$sock_a")"

# 2) Recorded pid is dead → start (target irrelevant).
echo "$dead" > "$pid_file"; printf '%s' "$sock_a" > "$target_file"
check "dead relay pid → start" start "$(_agent_bridge_decide "$pid_file" "$target_file" "$sock_a")"

# 3) Live pid, recorded target == current socket → reuse.
echo "$live" > "$pid_file"; printf '%s' "$sock_a" > "$target_file"
check "live relay on current socket → reuse" reuse "$(_agent_bridge_decide "$pid_file" "$target_file" "$sock_a")"

# 4) THE BUG: live pid, recorded target != current (host agent socket rotated) → restart.
echo "$live" > "$pid_file"; printf '%s' "$sock_a" > "$target_file"
check "live relay on rotated socket → restart" restart "$(_agent_bridge_decide "$pid_file" "$target_file" "$sock_b")"

# 5) target-alive helper: a live unix socket is alive; a vanished path is not.
python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$sock_a" 2>/dev/null || true
printf '%s' "$sock_a" > "$target_file"
_agent_bridge_target_alive "$target_file" && r=yes || r=no
check "target_alive → yes for a live unix socket" yes "$r"

printf '%s' "$tmp/gone.sock" > "$target_file"
_agent_bridge_target_alive "$target_file" && r=yes || r=no
check "target_alive → no for a vanished socket" no "$r"

# 6) Relay loop (_agent_relay_run): must follow the gateway. A relay left bound to a gateway
# address that no longer exists is the stale-relay bug (vmnet subnet moved 64.x -> 65.x).
# `_vfkit_gateway` is faked by a file: empty = bridge gone (fails), else the bind address.
gwfile="$tmp/gw"
_vfkit_gateway() { local g; g=$(cat "$gwfile" 2>/dev/null) || return 1; [ -n "$g" ] && printf '%s' "$g"; }
export AGENT_RELAY_POLL=0.2
( sleep 60; echo "✗ suite watchdog: hung (relay holds the caller's stdout?)"; kill -9 $$ ) & watchdog=$!
trap 'for c in $(_agent_relay_children "${relay:-0}"); do kill "$c" 2>/dev/null; done; kill $watchdog ${relay:-} $upstream 2>/dev/null; rm -rf "$tmp"' EXIT

usock="$tmp/up.sock"
python3 - "$usock" <<'PY' &
import socket, sys, os
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8)
while True:
    c, _ = s.accept(); c.sendall(b"pong"); c.close()
PY
upstream=$!
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
probe() { python3 -c '
import socket, sys
try:
    c = socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1); c.settimeout(1)
    print(c.recv(8).decode())
except OSError:
    print("down")' "$port"; }
wait_for() { # <want> ; poll up to ~10s
  local i; for i in $(seq 1 50); do [ "$(probe)" = "$1" ] && { echo "$1"; return; }; sleep 0.2; done; probe; }

echo 127.0.0.1 > "$gwfile"
# Started inside $( ): hangs unless the relay detaches its own stdio.
# nix-vm runs under `set -euo pipefail` and the backgrounded relay inherits it: mirror that here.
relay=$( ( set -euo pipefail; _agent_relay_run "$port" "$usock" & echo $! ) )
check "relay serves while the gateway exists" pong "$(wait_for pong)"

: > "$gwfile"
check "relay unbinds when the gateway disappears" down "$(wait_for down)"

echo 127.0.0.1 > "$gwfile"
check "relay rebinds when the gateway returns" pong "$(wait_for pong)"

# 7) _agent_relay_kill: stops the loop AND its socat child (doctor's repair must not leak a loop
# that keeps the port while dialing a dead socket).
echo "$relay" > "$pid_file"
_agent_relay_kill "$pid_file"
check "relay_kill stops the loop and frees the port" down "$(wait_for down)"
kill -0 "$relay" 2>/dev/null && r=alive || r=dead
check "relay_kill ends the loop process" dead "$r"

echo "── agent-bridge suite: $pass passed, $fail failed ──"
[ "$fail" = 0 ]
