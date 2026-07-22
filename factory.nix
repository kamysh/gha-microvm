# mkRunner — the reusable GH-runner-microVM factory.
#
# SINGLE SOURCE OF TRUTH for one runner guest. Verified in isolation here; the
# same file lands at /etc/nixos/tartar/gha-runners/factory.nix (Home 1).
#
# Architecture (verified vs microvm.nix rev 0784796 by Software Architect x2 +
# Code Reviewer):
#   - Guests are declared INLINE via microvm.vms.<name>.config = mkRunner {...}
#     (NOT flake=). One `nixos-rebuild switch` builds + repoints + restarts.
#   - The factory owns ALL fleet-wide per-instance uniqueness (microvm.nix does
#     NO cross-VM collision check): hostName, TAP id (<=15 chars, eval-enforced),
#     MAC (required, no auto-gen — derived here), static IP, volume image,
#     vsock cid.
#
# mkRunner takes `pkgs`+`lib` from the caller (the /etc/nixos module) and returns
# a NixOS module (the guest config= body). It does NOT reference `inputs`
# (not in scope inside microvm.vms.<name>.config).
{ pkgs, lib }:

# Per-instance parameters. `index` drives the unique IP + vsock cid.
{ name              # instance id -> hostname, TAP name, volume, unit
, index             # 0-based; -> IP 172.18.0.(50+index), vsock cid (100+index)
, repoShare         # host path to the repo, shared read-only for the CI test
, inDir             # host dir shared ro at /mnt/gha-in: pre-computed devenv.sh
                    # (+ later the runner token). start.sh creates + populates it.
, vcpu ? 4
, mem  ? 8192
}:
let
  # Deterministic, collision-free, locally-administered UNICAST MAC from name.
  # 02 = locally-administered (bit1 set), unicast (bit0 clear); remaining 5
  # octets from sha256(name) so distinct names -> distinct MACs.
  h = builtins.hashString "sha256" name;      # 64 hex chars
  octet = n: builtins.substring (n * 2) 2 h;  # 2 hex chars = 1 octet
  mac = "02:${octet 0}:${octet 1}:${octet 2}:${octet 3}:${octet 4}";

  ipLast = 50 + index;                        # 172.18.0.50, .51, ...
  cid    = 100 + index;                       # host-global vsock CID (>=3)
  tapId  = "vm-${name}";                       # <= 15 chars (eval-enforced)

  selfTest = builtins.readFile ./selftest.sh;
in
# The guest NixOS module (the body of microvm.vms.<name>.config):
{
  system.stateVersion = "24.05";
  networking.hostName = name;
  networking.useNetworkd = true;

  users.users.root.password = "";
  services.getty.autologinUser = "root";

  # The guest does NOT carry a CI language toolchain (go/gcc/nodejs/cargo/…).
  # That comes from the DEVSHELL OF THE REPO UNDER TEST, delivered as a
  # pre-computed env.sh via the gha-in share and SOURCEd by the self-test (host
  # generates it with `nix print-dev-env`; the guest can't run `nix develop`
  # against the read-only store). So systemPackages here is only the guest
  # PLUMBING + the docker DAEMON: docker is a system-wide service
  # (virtualisation.docker.enable below), not a devShell package, so it stays
  # here; nix/git/coreutils/util-linux are the base tools the runner + self-test
  # always need regardless of the flake. curl is for the self-test's
  # published-port check — the guest otherwise has no HTTP client.
  environment.systemPackages = with pkgs; [
    nix git docker curl coreutils util-linux
  ];
  virtualisation.docker.enable = true;
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.settings.trusted-users = [ "root" ];

  microvm = {
    hypervisor = "cloud-hypervisor";
    inherit vcpu mem;

    # Unique host-global vsock CID -> enables `microvm -s <name>` + notify.
    vsock.cid = cid;

    shares = [
      { proto = "virtiofs"; tag = "ro-store"; source = "/nix/store"; mountPoint = "/nix/.ro-store"; }
      { proto = "virtiofs"; tag = "repo-src"; source = repoShare;    mountPoint = "/mnt/repo-src"; }
      # Host->guest handoff share (read-only): carries the pre-computed dev-env
      # (nix print-dev-env output) that the guest SOURCEs instead of running
      # `nix develop` (which would write to the ro store). Later also the runner
      # token. Host dir is created by start.sh next to the script.
      { proto = "virtiofs"; tag = "gha-in"; source = "${inDir}"; mountPoint = "/mnt/gha-in"; }
    ];

    interfaces = [{ type = "tap"; id = tapId; inherit mac; }];

    volumes = [{ mountPoint = "/var"; image = "${name}-var.img"; size = 40960; }];
  };

  # The guest uses systemd-networkd (useNetworkd) for its static IP below, but
  # `10-eth` matches Type=ether — which ALSO matches docker0 and docker's veth
  # pairs. Without excluding them, networkd CLAIMS docker's bridge/veths and
  # fights docker's own management, breaking published-port routing (docker run
  # -p then RSTs). Mark docker's interfaces UNMANAGED so docker owns them — the
  # same coexistence the HOST config uses (tartar/network.nix `19-docker`).
  systemd.network.networks."05-docker-unmanaged" = {
    matchConfig.Name = "docker* veth* br-*";
    linkConfig.Unmanaged = true;
  };

  systemd.network.networks."10-eth" = {
    # Match the microvm TAP-backed uplink specifically (its MAC), NOT every
    # ether device — so this never claims docker0/veth*.
    matchConfig.MACAddress = mac;
    networkConfig = {
      Address = "172.18.0.${toString ipLast}/24";
      Gateway = "172.18.0.1";
      DNS = "172.18.0.1";
    };
  };

  # Self-test oneshot. `path` MUST list every binary the script calls — a
  # systemd service has its OWN isolated PATH (this was a real bug).
  systemd.services.gha-selftest = {
    description = "GH-runner microVM self-test (build+test, no GitHub) — ${name}";
    wantedBy = [ "multi-user.target" ];
    after = [ "docker.service" "network-online.target" ];
    wants = [ "docker.service" "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StandardOutput = "journal+console";
      StandardError = "journal+console";
    };
    # A systemd service has a MINIMAL env with NO $HOME. git (--global writes
    # $HOME/.gitconfig), `nix develop`, and `go` all fail or misbehave without it
    # (`fatal: $HOME not set` observed). Set HOME + the caches so the whole
    # toolchain has a writable home under /root (the guest's autologin user).
    environment = {
      HOME = "/root";
      XDG_CACHE_HOME = "/root/.cache";
      GOCACHE = "/root/.cache/go-build";
      GOPATH = "/root/go";
    };
    # Every binary the self-test invokes must be on the unit's OWN path (a
    # systemd service has an isolated PATH). This is only the BASE plumbing +
    # the docker daemon client — the language toolchain (go/gcc/node) is NOT
    # here; the self-test SOURCEs /mnt/gha-in/env.sh (the repo's devShell, host-
    # generated via `nix print-dev-env`) which prepends go/gcc/node to PATH.
    path = with pkgs; [ nix git docker curl coreutils bash gnugrep gnused util-linux ];
    script = selfTest;
  };
}
