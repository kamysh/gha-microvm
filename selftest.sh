# GH-runner microVM self-test — verifies the GUEST, not any particular CI.
#
# EXACT body of the systemd gha-selftest unit (readFile'd into factory.nix).
# Standalone so it can be run in isolation under the SAME package set as the
# unit's `path` — catching missing-binary bugs (e.g. findmnt/util-linux) BEFORE
# any nixos-rebuild:
#   nix-shell -p nix git docker curl coreutils bash gnugrep util-linux \
#     --run 'bash selftest.sh'
#
# What it proves, in order: the read-only store share is mounted; the repo share
# can be cloned into writable /var; the host->guest devShell handoff arrives and
# sources; docker's daemon runs inside the guest; and a docker PUBLISHED PORT is
# reachable at loopback. That last one is the regression test that matters most —
# see the networkd note in factory.nix and the README.
#
# Substitute your own build/test steps after the checks below; everything here is
# repo-agnostic on purpose.
#
# No `set -e` (every check must run+report). DO set pipefail so a piped
# command's real exit code is used, not the last pipe element.
set +e
set -o pipefail

echo "================ GHA RUNNER SELF-TEST ================"

FAILED=""
note_fail() { FAILED="$FAILED $1"; }

# run_step LOGFILE CMD...: run CMD, capture combined output to LOGFILE, so the
# caller's `if` tests the COMMAND's exit code (never a pipe element's) and there
# is no SIGPIPE from an early-closing tail.
run_step () {
  local log="$1"; shift
  "$@" >"$log" 2>&1
}

echo "--- store share mounted + readable? ---"
if findmnt /nix/.ro-store >/dev/null 2>&1 && [ -n "$(ls -A /nix/store 2>/dev/null | head -1)" ]; then
  echo "  $(findmnt -no SOURCE,FSTYPE,OPTIONS /nix/.ro-store 2>/dev/null)"
  echo "  /nix/store entries: $(ls /nix/store | wc -l)"
  echo "GHATEST: PASS store-share"
else
  echo "  findmnt /nix/.ro-store:"; findmnt /nix/.ro-store 2>&1 || true
  echo "  nix mounts:"; findmnt -A 2>/dev/null | grep -i nix || true
  echo "GHATEST: FAIL store-share"; exit 0
fi

echo "--- clone repo (RO share -> writable /var) ---"
# The repo share is virtiofs-passthrough of the HOST tree, so its files carry
# the host user's uid (1000), while this self-test runs as root (uid 0) in the
# guest. Git's CVE-2022-24765 guard then refuses the repo as "dubious ownership".
# Pass the exception via `-c` on the clone itself, NOT `git config --global`:
# --global writes $HOME/.gitconfig and a systemd unit had no $HOME (fixed in the
# unit env, but -c is config-file-independent and can't silently no-op).
# Use `*` (trust all): git matched the exact GITDIR path (/mnt/repo-src/.git),
# not the worktree (/mnt/repo-src), so a scoped value missed. This is a throwaway
# self-test cloning ONE known mount as root — trusting all repos here is safe.
rm -rf /var/test-repo
if run_step /tmp/clone.log \
     git -c safe.directory='*' clone /mnt/repo-src /var/test-repo; then
  tail -3 /tmp/clone.log
  echo "GHATEST: PASS clone"
else
  tail -10 /tmp/clone.log
  echo "GHATEST: FAIL clone"; note_fail clone
fi

cd /var/test-repo 2>/dev/null || cd /var || true

# Bring in the repo's toolchain from the host-generated devShell env.
# The guest system deliberately does NOT carry a language toolchain (factory.nix
# systemPackages is plumbing + docker only). Instead the HOST pre-computed the
# devShell env with `nix print-dev-env <repo>#` into the gha-in share; we SOURCE
# it here. This is the whole point of the read-only-store design: the guest never
# runs `nix develop` (it can't — the shared /nix/store is ro); it sources a plain
# file whose absolute /nix/store paths resolve because that same store is shared.
#
# `set -a` exports every var env.sh assigns (PATH, CC, build flags, …) so the
# toolchain reaches subprocesses. AFTER sourcing, re-append the guest system PATH
# so the base plumbing + the docker CLIENT still resolve — print-dev-env's PATH is
# the devShell's alone and would otherwise drop docker/git/nix.
echo "--- source devShell env from gha-in (nix print-dev-env handoff) ---"
if [ -r /mnt/gha-in/env.sh ]; then
  set -a; . /mnt/gha-in/env.sh; set +a
  export PATH="$PATH:/run/current-system/sw/bin"
  echo "GHATEST: PASS env-source"
else
  echo "  /mnt/gha-in/env.sh MISSING or unreadable — the host (start.sh) must"
  echo "  generate it before boot. Without it the repo's toolchain is absent."
  echo "GHATEST: FAIL env-source"; note_fail env-source
fi

# Informational: report what the sourced devShell actually put on PATH. This is
# repo-specific by nature, so it is NOT a pass/fail gate — a Rust repo has no go,
# a Go repo has no cargo, and neither is a guest fault.
echo "--- [toolchain] what did the devShell provide? ---"
for b in go gcc cc node npm cargo rustc python3 java; do
  if command -v "$b" >/dev/null 2>&1; then
    printf '  %-8s %s\n' "$b" "$("$b" --version 2>&1 | head -1)"
  fi
done
echo "GHATEST: PASS toolchain-report"

echo "--- [docker] daemon up inside the guest? ---"
if run_step /tmp/dockerinfo.log docker info; then
  echo "  server: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
  echo "GHATEST: PASS docker-daemon"
else
  tail -20 /tmp/dockerinfo.log; echo "GHATEST: FAIL docker-daemon"; note_fail docker-daemon
fi

# ── The networkd regression test ───────────────────────────────────────────────
# A container with a PUBLISHED port must be reachable at 127.0.0.1 from inside
# the guest. This is the exact thing that broke when systemd-networkd claimed
# docker's bridge and veth pairs (see factory.nix "05-docker-unmanaged" and the
# README): the container ran fine, its own log was clean, `docker exec` into it
# worked — but every published-port connect from the guest was reset. Any CI that
# runs a service container (a database, a fake API) dies exactly here, so this is
# the check worth keeping permanently.
echo "--- [published-port] docker -p reachable at loopback? ---"
PORT=18080
CNAME=ghamicrovm-http
docker rm -f "$CNAME" >/dev/null 2>&1
if run_step /tmp/httpd.log docker run -d --name "$CNAME" -p "${PORT}:80" busybox:latest \
     sh -c 'mkdir -p /www && echo gha-microvm-ok > /www/index.html && exec httpd -f -p 80 -h /www'; then
  ok=""
  for _ in $(seq 1 20); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${PORT}/" 2>/dev/null | grep -q gha-microvm-ok; then
      ok=1; break
    fi
    sleep 1
  done
  if [ -n "$ok" ]; then
    echo "  GET http://127.0.0.1:${PORT}/ -> gha-microvm-ok"
    echo "GHATEST: PASS published-port"
  else
    echo "  published port never answered — the classic symptom of networkd"
    echo "  claiming docker's interfaces. Check: networkctl list | grep -E 'docker|veth'"
    echo "  (every docker* / veth* / br-* link must show 'unmanaged')."
    docker logs "$CNAME" 2>&1 | tail -10
    echo "GHATEST: FAIL published-port"; note_fail published-port
  fi
else
  tail -20 /tmp/httpd.log
  echo "  could not start the test container (image pull needs guest DNS —"
  echo "  see start.sh's dnsmasq step)."
  echo "GHATEST: FAIL published-port"; note_fail published-port
fi
docker rm -f "$CNAME" >/dev/null 2>&1

echo "================ GHA RUNNER SELF-TEST DONE ================"
if [ -z "$FAILED" ]; then
  echo "GHATEST: ALL-GREEN — the guest is a working CI host"
else
  echo "GHATEST: FAILURES —$FAILED"
fi
echo "GHATEST: COMPLETE"
