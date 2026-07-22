{
  description = "GH-runner microVM — isolated verification of the mkRunner factory + guest closure (build + self-test).";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.microvm.url = "github:microvm-nix/microvm.nix";
  inputs.microvm.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { self, nixpkgs, microvm }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;

      # The factory — the same file you drop into your own /etc/nixos.
      mkRunner = import ./factory.nix { inherit pkgs lib; };

      # The instance registry. SINGLE SOURCE OF TRUTH, shared with the host-side
      # scripts: start.sh/stop.sh read this same file with jq, so the TAP name,
      # socket names and share paths can never drift between the guest config and
      # the scripts that set up the host for it. (They used to be hardcoded
      # separately in three files, each with a "MUST match the others" comment.)
      #
      # Each entry: name (-> hostname, TAP, volume, unit), index (-> IP + vsock
      # cid), repoShare (host path shared read-only as the repo under test), and
      # inDir (host dir shared read-only at /mnt/gha-in, carrying the pre-computed
      # devShell env.sh). At fleet scale this is simply a longer list.
      instances = builtins.fromJSON (builtins.readFile ./instances.json);

      # Map instances -> nixosConfigurations, each via the microvm GUEST module +
      # the factory output. This mirrors microvm.vms.<name>.config = mkRunner{...}
      # (the host module force-merges the guest module for config=; here we
      # import it explicitly because we build a standalone nixosSystem to verify).
      mkGuestSystem = inst: nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [ microvm.nixosModules.microvm (mkRunner inst) ];
      };

      first = builtins.head instances;
    in {
      nixosConfigurations = lib.listToAttrs
        (map (inst: { name = inst.name; value = mkGuestSystem inst; }) instances);

      packages.${system} = {
        # `nix build .#toplevel` -> build the guest system closure (verification).
        default  = self.nixosConfigurations.${first.name}.config.system.build.toplevel;
        toplevel = self.nixosConfigurations.${first.name}.config.system.build.toplevel;
        runner   = self.nixosConfigurations.${first.name}.config.microvm.declaredRunner;
      };
    };
}
