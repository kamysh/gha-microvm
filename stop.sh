#!/usr/bin/env bash
# stop.sh — tear down the gha-microvm microVM's host-side network + scratch state.
#
# The VM process itself is stopped by Ctrl-C in the start.sh terminal (or by
# `microvm-shutdown`). This script removes the ROOT-created TAP and the
# unprivileged scratch artifacts (var image, sockets) so a re-run starts clean.
set -uo pipefail   # not -e: every cleanup step must run even if a prior one is a no-op

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Instance from instances.json — the SAME file flake.nix and start.sh read, so
# the TAP/socket names here cannot drift from the guest config.
command -v jq >/dev/null || { echo "FATAL: jq not found (needed to read instances.json)" >&2; exit 1; }
INSTANCE="${INSTANCE:-$(jq -r '.[0].name' "$here/instances.json")}"
NAME="$(jq -r --arg n "$INSTANCE" '.[] | select(.name == $n) | .name' "$here/instances.json")"
[ -n "$NAME" ] || { echo "FATAL: no instance named '$INSTANCE' in instances.json" >&2; exit 1; }
TAP="vm-${NAME}"
BRIDGE="${BRIDGE:-microvm}"

echo "== gha-microvm: stop microVM (instance=$NAME) =="

# 1) Root: delete the TAP (idempotent).
del_tap() {
  if [ -e "/sys/class/net/$TAP" ]; then
    ip link delete "$TAP" && echo "   removed TAP $TAP"
  else
    echo "   TAP $TAP already gone"
  fi
}
if [ "$(id -u)" -eq 0 ]; then
  del_tap
else
  sudo bash -c "$(declare -f del_tap); TAP='$TAP'; del_tap"
fi

# 2) Kill any lingering ROOT virtiofsd/supervisord tree from a crashed run.
if sudo pkill -f "bin/virtiofsd-run" 2>/dev/null; then echo "   stopped stray virtiofsd"; fi
sudo pkill -f "virtiofsd .*${NAME}-virtiofs" 2>/dev/null

# 2b) Stop stray dnsmasq + undo its bridge DNS firewall rules.
if sudo pkill -f "dnsmasq.*172.18.0.1" 2>/dev/null; then echo "   stopped stray dnsmasq"; fi
sudo iptables -D INPUT -i "$BRIDGE" -p udp --dport 53 -j ACCEPT 2>/dev/null
sudo iptables -D INPUT -i "$BRIDGE" -p tcp --dport 53 -j ACCEPT 2>/dev/null

# 3) Remove scratch artifacts. The .img / runner .sock are our uid; the
#    virtiofsd .sock and all .pid files are ROOT-owned, so remove via sudo.
for f in "$here"/*.img "$here/${NAME}.sock" "$here/${NAME}.sock.lock"; do
  [ -e "$f" ] && rm -f "$f" && echo "   removed $(basename "$f")"
done
sudo rm -f "$here/${NAME}"-virtiofs-*.sock "$here"/*.pid "$here"/*.log 2>/dev/null && \
  echo "   removed root-owned sockets/pids/logs"

echo "   done."
