# Licensed under the Apache-2.0 license

{
  description = "Caliptra Raspberry PI Host Runner Image";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-25.11";
    rtool.url = "github:chipsalliance/caliptra-infra?dir=ci-tools/github-runner";
    fpga-boss.url = "github:chipsalliance/caliptra-infra?dir=ci-tools/fpga-boss";
  };

  outputs =
    {
      self,
      nixpkgs,
      rtool,
      fpga-boss,
      ...
    }@inputs:
    let
      pkgs = nixpkgs.legacyPackages.aarch64-linux;
      rtool-bin = rtool.packages.aarch64-linux.default;
      fpga-boss-bin = fpga-boss.packages.aarch64-linux.default;
      keys = import ./ssh_keys.nix;
    in
    {
      nixosConfigurations."caliptra-hostrunner0" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "0";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/kir-0.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.10/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner1" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "1";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/kir-1.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.11/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner2" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "2";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/kir-2.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.2/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner3" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "3";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/kir-3.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.13/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner-bo0" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "0";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.nine_elements_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/bo-0.nix
        ];
      };
      nixosConfigurations."caliptra-hostrunner-svl0" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "0";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/svl-0.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.20/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner-svl1" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "1";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/svl-1.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.21/24"; })
        ];
      };
      nixosConfigurations."caliptra-hostrunner-svl2" = nixpkgs.lib.nixosSystem {
        system = "aarch64-linux";
        specialArgs = {
          identifier = "2";
          user = "hostrunner";
          rtool = rtool-bin;
          fpga-boss = fpga-boss-bin;
          ssh_keys = keys.googler_keys;
        };
        modules = [
          ./configuration.nix
          ./hostrunners/svl-2.nix
          # Reachable over a WireGuard gateway.
          (import ./wireguard.nix { address = "10.100.0.22/24"; })
        ];
      };
    };
}
