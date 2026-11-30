{
  description = "Stateless edge VPS: WireGuard + HAProxy forwarder, netbooted from this repo's GitHub releases";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (nixpkgs) lib;

      site = import ./edge.nix;
      mkBundle = import ./lib/bundle.nix { inherit pkgs lib; };
      bundle = mkBundle site;

      edge = lib.nixosSystem {
        inherit system;
        modules = [
          ./modules/edge.nix
          ./modules/netboot.nix
        ];
      };
    in
    {
      nixosModules = {
        edge = ./modules/edge.nix;
        netboot = ./modules/netboot.nix;
      };
      nixosConfigurations.edge = edge;
      lib = { inherit mkBundle; };

      packages.${system} = {
        inherit bundle;
        make-release = pkgs.callPackage ./lib/make-release.nix { };
        ipxe-iso = pkgs.callPackage ./lib/ipxe.nix { };
        release = import ./lib/release.nix { inherit (pkgs) runCommand writeText; } {
          kernel = "${edge.config.system.build.kernel}/${edge.config.system.boot.loader.kernelFile}";
          initrd = "${edge.config.system.build.netbootRamdisk}/initrd";
          inherit (edge.config.system.build) toplevel;
          inherit (edge.config.boot) kernelParams;
          inherit bundle;
        };
        default = self.packages.${system}.release;
      };

      checks.${system} = {
        leak = pkgs.callPackage ./lib/leak-check.nix {
          inherit bundle site;
          src = self;
        };
        vm = pkgs.testers.runNixOSTest (import ./tests/edge.nix { inherit self; });
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
