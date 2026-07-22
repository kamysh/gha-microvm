#!/usr/bin/env bash
# start.sh — bring up the gha-microvm microVM standalone (no /etc/nixos).
#
# WHY two privilege levels (read from microvm.nix rev 0784796, not guessed):
#   * The TAP must be created by ROOT — nixos-modules/microvm/interfaces.nix:30
#     runs `ip tuntap add name <id> mode tap user <u> vnet_hdr` in the
#     microvm-tap-interfaces@ service (root). The unprivileged runner CANNOT
#     create it (CAP_NET_ADMIN); that was the original `ConfigureTap:
#     Operation not permitted` failure.
#   * cloud-hypervisor opens the TAP by NAME, pre-existing — cloud-hypervisor.nix
#     :258 emits `--net tap=<id>,...` (only macvtap uses fd=). So the TAP must
#     exist and be up BEFORE the runner starts.
#   * virtiofsd for the /nix/store + repo shares is started BY THE RUNNER itself
#     (nixos-modules/microvm/virtiofsd/default.nix: virtiofsd-run under the
#     runner's supervisord), and the flake app `.#runner` == declaredRunner/
#     bin/microvm-run is the sanctioned standalone entrypoint. So no manual
#     virtiofsd step is needed — only the TAP.
#
# This script does exactly the root network setup the host module would do,
# then execs the unprivileged runner. Everything else (shares, hypervisor)
# the runner does itself.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- instance: read from instances.json, the SAME file flake.nix reads ---
# Everything below derives from it, so the TAP/socket/share names cannot drift
# from the guest config (they used to be hardcoded independently here, in
# stop.sh and in flake.nix, each with a "MUST match" comment).
# Pick a different entry with: INSTANCE=<name> ./start.sh
command -v jq >/dev/null || { echo "FATAL: jq not found (needed to read instances.json)" >&2; exit 1; }
INSTANCE="${INSTANCE:-$(jq -r '.[0].name' "$here/instances.json")}"
inst_json="$(jq -e --arg n "$INSTANCE" '.[] | select(.name == $n)' "$here/instances.json")" \
  || { echo "FATAL: no instance named '$INSTANCE' in instances.json" >&2; exit 1; }

NAME="$(jq -r '.name'      <<<"$inst_json")"
INDEX="$(jq -r '.index'    <<<"$inst_json")"
REPO_SHARE="$(jq -r '.repoShare' <<<"$inst_json")"
GUEST_IN="$(jq -r '.inDir' <<<"$inst_json")"

TAP="vm-${NAME}"                     # factory: tapId = "vm-${name}"
BRIDGE="${BRIDGE:-microvm}"          # host bridge carrying 172.18.0.1/24
GUEST_IP="172.18.0.$((50 + INDEX))"  # factory: 172.18.0.$((50+index)) — informational
TAP_USER="${SUDO_USER:-$USER}"       # the unprivileged user that will run the VM

[ -d "$REPO_SHARE" ] || { echo "FATAL: repoShare '$REPO_SHARE' does not exist (edit instances.json)" >&2; exit 1; }
# virtiofsd AND microvm-run use socket/image paths RELATIVE to CWD, and they must
# agree. Pin CWD to $here so it never depends on where the script was invoked
# from (the classic relative-path-CWD trap).
cd "$here"

echo "== gha-microvm: start microVM =="
echo "   instance=$NAME tap=$TAP bridge=$BRIDGE guest-ip=$GUEST_IP run-user=$TAP_USER"
echo "   repo-share=$REPO_SHARE"

# Prime sudo ONCE up front with a single clear prompt. The script makes several
# root calls (TAP, dnsmasq, virtiofsd) at different points; without priming,
# each risks a fresh [sudo] password prompt buried mid-output — which looks like
# a hang. `sudo -v` caches the credential so every later sudo runs unattended.
if [ "$(id -u)" -ne 0 ]; then
  echo "-- priming sudo (root needed for TAP, dnsmasq, virtiofsd) ..."
  sudo -v || { echo "FATAL: sudo authentication failed" >&2; exit 1; }
fi

# 1) Build the runner artifact (unprivileged, pure). Fail loudly if it can't.
echo "-- building .#runner ..."
if ! RUNNER="$(nix build --no-link --print-out-paths "$here#runner")"; then
  echo "FATAL: nix build .#runner failed" >&2
  exit 1
fi
echo "   runner: $RUNNER"

# 1b) devShell handoff: generate the toolchain env ON THE HOST from the flake of
#     the REPO UNDER TEST, and drop it into the gha-in share for the guest to
#     SOURCE. The guest can't run `nix develop` (its /nix/store is read-only), so
#     we pre-compute `nix print-dev-env` here; the guest sources the resulting
#     env.sh, and its absolute /nix/store paths resolve because that same store
#     is shared read-only into the guest. This is the flake-handoff design: the
#     toolchain lives in the repo's own flake.nix, delivered as a plain file —
#     NOT baked into the guest system.
mkdir -p "$GUEST_IN"

# GC-pin the devShell closure so a host `nix-collect-garbage` between boots can't
# delete the /nix/store paths env.sh names (which would make the guest build
# explode on a missing path). `nix build --out-link <gcroot>` writes an INDIRECT
# gcroot symlink and REPLACES it in place on each run — so NO old gcroots pile
# up (unlike a --profile, which retains every generation). The reproducibility
# guarantee lives in the repo's committed flake.lock, not in retained roots; to
# use an older toolchain, check out an older flake.lock. Overwrite-in-place is
# therefore correct: exactly one live root, always the current flake's devShell.
GCROOT="$here/gcroots/${NAME}-devshell"
mkdir -p "$here/gcroots"
echo "-- pinning the repo's devShell (gcroot: $GCROOT) ..."
if ! nix build --out-link "$GCROOT" \
       "${REPO_SHARE}#devShells.$(nix eval --raw --impure --expr builtins.currentSystem).default"; then
  echo "FATAL: could not build/pin the devShell of $REPO_SHARE" >&2
  echo "       (check ${REPO_SHARE}/flake.nix evaluates and exposes a default devShell)" >&2
  exit 1
fi

# Emit the env the guest sources. Write to a temp file then atomically rename so
# the guest (if racing a boot) never sees a half-written env.sh.
echo "-- generating devShell env.sh -> $GUEST_IN/env.sh ..."
if ! nix print-dev-env "${REPO_SHARE}#" > "$GUEST_IN/env.sh.tmp"; then
  echo "FATAL: nix print-dev-env failed for ${REPO_SHARE}#" >&2
  rm -f "$GUEST_IN/env.sh.tmp"
  exit 1
fi
mv -f "$GUEST_IN/env.sh.tmp" "$GUEST_IN/env.sh"
echo "   env.sh: $(wc -l < "$GUEST_IN/env.sh") lines"

# TAP flags MUST match what the runner will demand of the tap, else cloud-
# hypervisor fails at boot with OpenTap(MultiQueueNoTapSupport). The host module
# derives these from declaredRunner.passthru.tapMultiQueue (interfaces.nix:11-13):
# always vnet_hdr; add multi_queue iff tapMultiQueue (= vcpu>1, cloud-
# hypervisor.nix:103; the factory uses vcpu=4). Read it from the built runner so
# start.sh never drifts from the guest's vcpu setting.
TAP_FLAGS="vnet_hdr"
# --json (not --raw): the attr is a Boolean, and --raw refuses to coerce a bool.
if nix eval --json \
     "$here#nixosConfigurations.${NAME}.config.microvm.declaredRunner.passthru.tapMultiQueue" \
     2>/dev/null | grep -qx true; then
  TAP_FLAGS="vnet_hdr multi_queue"
fi
echo "   tap-flags: $TAP_FLAGS"

# 2) Sanity: the host bridge must exist (it comes from tartar/network.nix).
if [ ! -e "/sys/class/net/$BRIDGE" ]; then
  echo "FATAL: host bridge '$BRIDGE' not present. It is defined in" >&2
  echo "       /etc/nixos/tartar/network.nix and should be up on this host." >&2
  echo "       Check: ip link show $BRIDGE" >&2
  exit 1
fi

# The TAP is a host-global network interface created as root. It MUST be torn
# down whenever this script leaves — a failed boot, a normal exit, or Ctrl-C —
# so we never leak a stray `vm-<name>` TAP (a previous single-queue leak is exactly
# what motivated this). Hence: create the TAP, arm an EXIT trap, then run the VM
# as a FOREGROUND CHILD (not `exec`). `exec` would replace this shell and drop
# the trap, so on a runner crash the TAP would survive. A foreground child keeps
# the trap live for the whole VM lifetime and cleans up on every exit path.

# Root-run helpers. When unprivileged, re-enter via sudo carrying the vars.
run_root() {  # run_root <fn-name> — runs the named function as root with the env it needs
  local fn="$1"
  if [ "$(id -u)" -eq 0 ]; then
    "$fn"
  else
    sudo bash -c "$(declare -f "$fn"); TAP='$TAP' BRIDGE='$BRIDGE' TAP_USER='$TAP_USER' TAP_FLAGS='$TAP_FLAGS'; $fn"
  fi
}

# 3) Root: (re)create the TAP and attach it to the bridge. Idempotent.
#    Mirrors interfaces.nix tap-up + tartar/network.nix vm-* -> bridge.
setup_tap() {
  if [ -e "/sys/class/net/$TAP" ]; then
    ip link delete "$TAP"
  fi
  ip tuntap add name "$TAP" mode tap user "$TAP_USER" $TAP_FLAGS
  ip link set "$TAP" master "$BRIDGE"
  ip link set "$TAP" up
}
teardown_tap() {
  if [ -e "/sys/class/net/$TAP" ]; then
    ip link delete "$TAP"
  fi
}

echo "-- creating TAP $TAP (needs root) ..."
run_root setup_tap
echo "   TAP up: $(ip -br link show "$TAP" 2>/dev/null || echo MISSING)"

# 3b) Guest DNS. The guest is configured with DNS=172.18.0.1 (the bridge host IP,
#     factory.nix), but NOTHING listens there: host systemd-resolved binds only
#     127.0.0.53. So guest lookups fail ("Temporary failure in name resolution"
#     for registry-1.docker.io / GOPROXY). For the scratch phase, run a throwaway
#     dnsmasq as root, bound to 172.18.0.1:53 on the bridge, forwarding to the
#     host's real upstream. NAT out wlp3s0 (tartar/network.nix) + ip_forward=1
#     (already on) carry the traffic. Torn down by cleanup(). At step 5 this
#     becomes services.resolved/dnsmasq in the tartar config.
#     Upstream = the host's current real resolver (read live, not hardcoded).
#     NB: do NOT use `awk '{...; exit}'` on the resolvectl pipe — the early exit
#     closes the pipe, resolvectl (which keeps writing) gets SIGPIPE, and under
#     `set -o pipefail` the pipeline returns 141, which `set -e` turns into a
#     SILENT script death (this exact bug stalled the run after "TAP up").
#     Let awk drain ALL input, then take the first match with head -1.
UPSTREAM_DNS="$(resolvectl status 2>/dev/null | awk '/Current DNS Server:/{print $4}' | head -1)"
[ -n "$UPSTREAM_DNS" ] || UPSTREAM_DNS="$(awk '/^nameserver/{print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null | head -1)"
[ -n "$UPSTREAM_DNS" ] || UPSTREAM_DNS="1.1.1.1"   # last-resort public
DNSMASQ_PIDFILE="$here/dnsmasq.pid"
# dnsmasq is not on the system PATH here (only in the store), and sudo resets
# PATH anyway — resolve its absolute path and invoke it explicitly.
DNSMASQ_BIN="$(command -v dnsmasq || true)"
[ -x "$DNSMASQ_BIN" ] || DNSMASQ_BIN="$(nix build --no-link --print-out-paths nixpkgs#dnsmasq 2>/dev/null)/bin/dnsmasq"
if [ ! -x "$DNSMASQ_BIN" ]; then
  echo "FATAL: could not locate a dnsmasq binary" >&2; exit 1
fi
echo "-- starting dnsmasq on 172.18.0.1:53 -> $UPSTREAM_DNS (guest resolver) ..."
echo "   dnsmasq: $DNSMASQ_BIN"
sudo "$DNSMASQ_BIN" \
  --interface="$BRIDGE" --bind-interfaces \
  --listen-address=172.18.0.1 \
  --no-resolv --no-hosts \
  --server="$UPSTREAM_DNS" \
  --pid-file="$DNSMASQ_PIDFILE" \
  2>/tmp/gha-dnsmasq.err \
  || { echo "WARN: dnsmasq failed to start (guest DNS will fail):"; cat /tmp/gha-dnsmasq.err >&2; }
# Open the firewall for guest->host DNS on the bridge (host firewall may drop it).
sudo iptables -I INPUT -i "$BRIDGE" -p udp --dport 53 -j ACCEPT 2>/dev/null
sudo iptables -I INPUT -i "$BRIDGE" -p tcp --dport 53 -j ACCEPT 2>/dev/null

# 4) virtiofsd for the shares. CORRECTION vs an earlier wrong assumption:
#    microvm-run does NOT start virtiofsd. In the host module a SEPARATE service
#    (microvm-virtiofsd@<name>) starts `bin/virtiofsd-run` (a supervisord tree,
#    one virtiofsd per share) BEFORE the VM; cloud-hypervisor's --fs connects to
#    the sockets it creates. Standalone we must do the same, or the VM dies after
#    60s with `VhostUserConnect(... No such file or directory)` on
#    <name>-virtiofs-ro-store.sock (observed). So: launch virtiofsd-run in the
#    background, wait for BOTH sockets, then boot.
#    Sockets (verified from the built runner, relative to CWD):
STORE_SOCK="$here/${NAME}-virtiofs-ro-store.sock"
REPO_SOCK="$here/${NAME}-virtiofs-repo-src.sock"

# virtiofsd-run MUST run as ROOT: its supervisord.conf hardcodes `user=root`, so
# a nonroot launch dies with "Can't drop privilege as nonroot user" (observed).
# This matches the host module's root `microvm-virtiofsd@` service. The sockets
# it creates are group-owned `kvm` (--socket-group=kvm), and the invoking user is
# in `kvm` (tartar/default.nix), so the UNPRIVILEGED cloud-hypervisor can still
# connect — exactly the host module's root-virtiofsd + kvm-socket design.
#
# Run it in its own session (setsid) as root so cleanup can kill the WHOLE
# supervisord tree (supervisord + N virtiofsd children) by process-group, as root.
# virtiofsd creates its sockets RELATIVE to CWD (--socket-path=<name>-...sock),
# and cloud-hypervisor later looks for them relative to ITS cwd. Both must be
# $here. Force root's cwd to $here so the sockets land where the runner expects.
echo "-- starting virtiofsd as root (shares: /nix/store ro, repo) ..."
sudo setsid bash -c "cd '$here' && exec '$RUNNER/bin/virtiofsd-run'" >/dev/null 2>&1 &

# Single cleanup for everything we started, on ANY exit path (fail/normal/Ctrl-C):
# stop the root virtiofsd tree, remove the TAP (root), drop stale sockets.
cleanup() {
  trap - EXIT INT TERM   # idempotent: don't re-enter
  echo "-- cleanup ..."
  # Kill the root virtiofsd supervisord tree. It runs as root in its own session,
  # so kill it as root by matching the run script (robust against PID reparenting).
  if sudo pkill -f "bin/virtiofsd-run" 2>/dev/null; then
    echo "   virtiofsd stopped"
  fi
  sudo pkill -f "virtiofsd .*${NAME}-virtiofs" 2>/dev/null   # any stray virtiofsd children
  # Stop the throwaway dnsmasq + undo its firewall rules.
  if [ -f "$DNSMASQ_PIDFILE" ]; then
    sudo kill "$(cat "$DNSMASQ_PIDFILE" 2>/dev/null)" 2>/dev/null && echo "   dnsmasq stopped"
  fi
  sudo pkill -f "dnsmasq.*172.18.0.1" 2>/dev/null           # belt-and-suspenders
  sudo iptables -D INPUT -i "$BRIDGE" -p udp --dport 53 -j ACCEPT 2>/dev/null
  sudo iptables -D INPUT -i "$BRIDGE" -p tcp --dport 53 -j ACCEPT 2>/dev/null
  echo "-- removing TAP $TAP ..."
  run_root teardown_tap
  # virtiofsd/supervisord run as ROOT and leave root-owned .sock/.pid files in
  # $here; remove them as root (an unprivileged rm can't). <name>.sock is the
  # runner's own (our uid) but sudo rm -f clears it too.
  sudo rm -f "$here/${NAME}"-virtiofs-*.sock "$here/${NAME}"-virtiofs-*.sock.pid \
             "$here"/supervisord.pid "$here"/supervisord.log "$here"/dnsmasq.pid \
             "$here/${NAME}.sock" "$here/${NAME}.sock.lock" 2>/dev/null
}
trap cleanup EXIT INT TERM

# Wait (bounded) for BOTH virtiofsd sockets to appear before booting the VM.
# virtiofsd runs as root in its own session; detect its death by the process
# (pgrep) rather than the backgrounded sudo PID (which reparents / exits early).
echo -n "   waiting for virtiofsd sockets"
for _ in $(seq 1 50); do   # ~10s max (50 * 0.2s)
  if [ -S "$STORE_SOCK" ] && [ -S "$REPO_SOCK" ]; then break; fi
  if ! sudo pgrep -f "bin/virtiofsd-run" >/dev/null 2>&1; then
    echo; echo "FATAL: virtiofsd exited before creating its sockets" >&2; exit 1
  fi
  echo -n "."; sleep 0.2
done
echo
if ! { [ -S "$STORE_SOCK" ] && [ -S "$REPO_SOCK" ]; }; then
  echo "FATAL: virtiofsd sockets did not appear in time" >&2
  echo "   store: $([ -S "$STORE_SOCK" ] && echo up || echo MISSING)" >&2
  echo "   repo:  $([ -S "$REPO_SOCK" ]  && echo up || echo MISSING)" >&2
  exit 1
fi
echo "   virtiofsd sockets ready"

# 5) Run the VM as a foreground child (so the trap stays live for its lifetime).
echo "-- launching runner (unprivileged, run-user=$TAP_USER) ..."
echo "   watch for: GHATEST: PASS store-share / clone / go-build / go-test / docker"
echo "============================================================"
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ]; then
  # If the whole script was sudo'd, drop back to the invoking user for the VM.
  sudo -u "$SUDO_USER" -- "$RUNNER/bin/microvm-run"
else
  "$RUNNER/bin/microvm-run"
fi
# On return here (VM exited/crashed) or Ctrl-C, `cleanup` runs via the trap.
