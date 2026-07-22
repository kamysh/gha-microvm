# gha-microvm — a GitHub Actions runner in a NixOS microVM

A reusable factory (`factory.nix`) for running CI inside a **cloud-hypervisor
microVM** via [microvm.nix](https://github.com/microvm-nix/microvm.nix), plus a
standalone harness (`start.sh` / `selftest.sh`) that boots one guest and proves
it is a working CI host — **without** touching `/etc/nixos` and without talking
to GitHub.

The point of the standalone harness is that a guest closure can be verified in
isolation before the same `factory.nix` is dropped into a real NixOS config,
where a mistake costs a `nixos-rebuild switch` on a live host.

**Why a microVM rather than a container:** a real kernel boundary per job. The
trade-off is cost — a VM needs pre-allocated RAM and takes seconds to boot,
which suits long-running or hostile workloads far better than bursty CI. If you
want the cheap-when-idle option instead, see
[gha-dind](https://github.com/kamysh/gha-dind), which runs the same idea as
Docker-in-Docker containers.

---

## Design

**The guest carries no language toolchain.** `factory.nix` installs only
plumbing (nix, git, docker, curl, coreutils, util-linux) plus the docker
*daemon*. The toolchain comes from the **devShell of the repo under test**,
handed over as a plain file:

1. the host runs `nix print-dev-env <repo>#` and writes `env.sh` into a
   read-only share (`/mnt/gha-in`);
2. the guest **sources** that file.

The guest can't run `nix develop` itself — its `/nix/store` is shared
**read-only** — but every absolute store path in `env.sh` resolves, because it is
the *same store*. So the CI toolchain is versioned by the repo's own
`flake.lock`, never baked into the guest image.

**The factory owns all per-instance uniqueness.** microvm.nix does no cross-VM
collision checking, so `factory.nix` derives, from `name` + `index`: the
hostname, TAP id (≤15 chars, eval-enforced), MAC (required — no auto-generation;
derived from `sha256(name)` so distinct names can't collide), static IP, volume
image and vsock CID.

**One registry, one source of truth.** `instances.json` is read by `flake.nix`
*and* by `start.sh`/`stop.sh` (via `jq`). Adding a guest is one JSON entry.

```
factory.nix       the reusable guest module — this is the part worth stealing
flake.nix         instance registry -> nixosConfigurations + packages
instances.json    the registry itself (name, index, repoShare, inDir)
start.sh          host-side: TAP, dnsmasq, virtiofsd, then boots the guest
stop.sh           tears down the TAP + scratch state
selftest.sh       the guest self-test (readFile'd into a systemd unit)
```

## Use

```sh
$EDITOR instances.json      # set repoShare to the repo you want to test,
                            # and inDir to <this checkout>/guest-in/<name>
./start.sh                  # builds, boots, runs the self-test on the console
./stop.sh                   # after Ctrl-C, clean up host state
```

Requirements: NixOS (or Nix with flakes), `cloud-hypervisor`, `jq`, a host bridge
carrying `172.18.0.1/24` (default name `microvm`, override with `BRIDGE=`), and
`sudo` — the TAP and virtiofsd must be created as root, the VM itself runs
unprivileged.

`selftest.sh` checks the store share, cloning the repo share into writable
`/var`, the devShell handoff, docker's daemon, and a published container port.
Substitute your own build/test steps after those checks — everything shipped
here is deliberately repo-agnostic.

---

## The gotcha this repo exists to document

**Docker's published ports are unreachable inside a NixOS microVM guest that
uses systemd-networkd — unless you tell networkd to leave docker alone.**

Symptoms, all at once: a service container starts fine and its own log is clean;
`docker exec` into it works; `psql`/`curl` *inside* the container works; but every
connect to the published port from the guest gets `connection reset by peer`. The
same workflow passes on GitHub-hosted runners, which makes it look like a CI bug.

**Root cause:** the guest needs `networking.useNetworkd = true` for its static IP,
and a naive uplink network matches `Type=ether` — which *also* matches `docker0`
and every `veth` pair docker creates. networkd claims them and fights docker's own
management of those links.

**Fix** (both halves are required, see `factory.nix`):

```nix
# 1. Mark docker's interfaces unmanaged so docker owns them.
systemd.network.networks."05-docker-unmanaged" = {
  matchConfig.Name = "docker* veth* br-*";
  linkConfig.Unmanaged = true;
};

# 2. Match the uplink by MAC, not by Type=ether, so it can never
#    claim docker0/veth* in the first place.
systemd.network.networks."10-eth".matchConfig.MACAddress = mac;
```

Verify with `networkctl list`: every `docker*` / `veth*` / `br-*` link must read
`unmanaged`. `selftest.sh`'s `published-port` check is the permanent regression
test for exactly this.

### Dead ends — tried, reverted, do not re-add

Each of these looks plausible and none of them is the bug. If you find yourself
reaching for one, the real fault is elsewhere:

- `userland-proxy = false`
- `net.ipv4.conf.all.route_localnet = 1`
- adding `docker0` to `networking.firewall.trustedInterfaces`
- `docker network host`
- disabling TLS via `PGSSLMODE` / `sslmode=disable`
- `pg_isready`'s `--host` flag as a readiness gate
- applying init SQL via `docker exec` instead of the initdb volume mount

The lesson: docker inside a NixOS microVM just needs networkd told to keep its
hands off docker's interfaces. If you are patching sysctls, the userland proxy, or
the firewall, you are treating a symptom.

## Other things worth knowing

- **A systemd unit has its own PATH and no `$HOME`.** The self-test unit lists
  every binary it calls in `path`, and sets `HOME=/root` plus cache dirs — `git`,
  `nix` and `go` all misbehave without a writable home (`fatal: $HOME not set`).
- **virtiofsd must run as root**, and it is *not* started by `microvm-run`. In a
  real NixOS host config a separate `microvm-virtiofsd@` service starts it; the
  standalone `start.sh` does the same, or the VM dies after 60s with
  `VhostUserConnect(... No such file or directory)`.
- **The guest needs a resolver.** It is configured with `DNS=172.18.0.1` (the
  bridge host IP) but nothing listens there by default — host systemd-resolved
  binds only `127.0.0.53`. `start.sh` runs a throwaway dnsmasq for the scratch
  phase; a permanent setup wants `services.dnsmasq` on the host.
- **The repo share is uid-mismatched.** It is a virtiofs passthrough of the host
  tree (uid 1000) while the guest self-test runs as root, so git's
  `CVE-2022-24765` guard rejects it. Pass `-c safe.directory='*'` on the clone
  itself — `git config --global` writes `$HOME/.gitconfig` and silently no-ops
  when the unit has no `$HOME`.

---

## License

Apache License 2.0 — see [LICENSE](LICENSE).
Contributions are subject to the [Contributor License Agreement](CLA.md).
