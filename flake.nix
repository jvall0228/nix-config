{
  description = "javels — multi-platform nix config";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote/v1.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    stylix = {
      url = "github:nix-community/stylix/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    walker = {
      url = "github:abenz1267/walker";
      # elephant (walker's backend) needs buildGo127Module, which only exists in
      # unstable — stable nixpkgs-25.11 tops out at Go 1.26.
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    astal = {
      url = "github:aylur/astal";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    ags = {
      url = "github:aylur/ags";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.astal.follows = "astal";
    };

    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-25.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Hermes Agent (Nous Research), for the Mac mini. Pinned to a release tag;
    # bump the tag to upgrade. Keeps its own nixpkgs on purpose: its uv2nix
    # Python build is tested against that one. Its home-manager input is only
    # for its own checks, so share ours.
    hermes-agent = {
      url = "github:NousResearch/hermes-agent/v0.23.6";
      inputs.home-manager.follows = "home-manager";
    };

  };

  outputs = { self, nixpkgs, nixpkgs-unstable, home-manager, nixos-hardware, disko, lanzaboote, stylix, walker, ags, astal, nix-darwin, ... }@inputs:
    let
      user = "javels";
      unstableFor = system: import nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };
      faTests = system:
        let pkgs = nixpkgs.legacyPackages.${system}; in
        pkgs.runCommand "fleet-admin-fa-tests" { nativeBuildInputs = [ pkgs.python3 ]; } ''
          cp ${./modules/shared/fleet-admin}/{fa.py,test_fa.py,ops.nix} .
          python3 -m unittest -v test_fa
          touch $out
        '';
      hmConfig = system: { headless ? false }: {
        home-manager = {
          useGlobalPkgs = true;
          useUserPackages = true;
          users.${user} = import ./home/default.nix;
          extraSpecialArgs = { inherit inputs user system headless; unstable = unstableFor system; };
          backupFileExtension = "backup";
        };
      };
    in
    {
      # ── NixOS hosts ──────────────────────────────────────────
      nixosConfigurations.thinkpad = let system = "x86_64-linux"; in nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs user; unstable = unstableFor system; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          disko.nixosModules.disko
          lanzaboote.nixosModules.lanzaboote
          ./hosts/thinkpad/default.nix
          ./hosts/thinkpad/disko.nix
          ./modules/shared/nix.nix
          ./modules/nixos/core.nix
          ./modules/nixos/audio.nix
          ./modules/nixos/nvidia.nix
          ./modules/nixos/hyprland.nix
          ./modules/nixos/cua.nix
          ./modules/nixos/power.nix
          ./modules/nixos/stylix.nix
          ./modules/nixos/greetd.nix
          ./modules/nixos/agent-context.nix
          stylix.nixosModules.stylix

          nixos-hardware.nixosModules.common-cpu-amd
          nixos-hardware.nixosModules.common-pc-laptop
          nixos-hardware.nixosModules.common-pc-laptop-ssd

          home-manager.nixosModules.home-manager
          (hmConfig system {})
        ];
      };

      nixosConfigurations.do-nixbox = let system = "x86_64-linux"; in nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs user; unstable = unstableFor system; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          disko.nixosModules.disko
          ./hosts/do-nixbox/default.nix
          ./hosts/do-nixbox/disko.nix
          ./modules/shared/nix.nix
          ./modules/nixos/agent-context.nix
          home-manager.nixosModules.home-manager
          (hmConfig system { headless = true; })
        ];
      };

      # Homelab admin VM (Proxmox), the later home of the fa broker (your Mac
      # runs it for now). No home-manager: it only runs the broker and the
      # agent user. See docs/fleet-admin.md.
      nixosConfigurations.fleet-admin = let system = "x86_64-linux"; in nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs user; unstable = unstableFor system; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          disko.nixosModules.disko
          ./hosts/fleet-admin/default.nix
          ./hosts/fleet-admin/disko.nix
          ./modules/shared/nix.nix
          ./modules/nixos/fleet-admin.nix
        ];
      };

      # ── Checks ─────────────────────────────────────────────
      checks.x86_64-linux.thinkpad =
        self.nixosConfigurations.thinkpad.config.system.build.toplevel;
      checks.x86_64-linux.do-nixbox =
        self.nixosConfigurations.do-nixbox.config.system.build.toplevel;
      checks.x86_64-linux.fleet-admin =
        self.nixosConfigurations.fleet-admin.config.system.build.toplevel;
      # Unit tests for the fa broker (fake provider on loopback, no network).
      checks.x86_64-linux.fleet-admin-fa = faTests "x86_64-linux";

      # ── Darwin hosts ────────────────────────────────────────
      darwinConfigurations.macbook-pro = let system = "aarch64-darwin"; in nix-darwin.lib.darwinSystem {
        specialArgs = { inherit inputs user; unstable = unstableFor system; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          ./hosts/macbook-pro/default.nix
          ./modules/shared/nix.nix
          ./modules/darwin/core.nix
          ./modules/darwin/workstation.nix
          ./modules/darwin/fleet-admin.nix
          stylix.darwinModules.stylix
          ./modules/darwin/stylix.nix

          home-manager.darwinModules.home-manager
          (hmConfig system {})
        ];
      };

      # Mac mini: always-on Hermes Agent box (docs/mac-mini-hermes.md).
      darwinConfigurations.mac-mini = let system = "aarch64-darwin"; in nix-darwin.lib.darwinSystem {
        specialArgs = { inherit inputs user; unstable = unstableFor system; };
        modules = [
          { nixpkgs.hostPlatform = system; }
          ./hosts/mac-mini/default.nix
          ./modules/shared/nix.nix
          ./modules/darwin/core.nix
          ./modules/darwin/server.nix
          ./modules/darwin/hermes.nix

          home-manager.darwinModules.home-manager
          (hmConfig system { headless = true; })
        ];
      };

      # ── Checks ─────────────────────────────────────────────
      checks.aarch64-darwin.macbook-pro =
        self.darwinConfigurations.macbook-pro.system;
      checks.aarch64-darwin.mac-mini =
        self.darwinConfigurations.mac-mini.system;
      checks.aarch64-darwin.fleet-admin-fa = faTests "aarch64-darwin";

      # TODO: Add nixosConfigurations.proxmox-vm (skip nvidia/hyprland/power, use headless hmConfig)
      #       (fleet-admin is a Proxmox VM too, but deliberately minimal and without home-manager)
      # TODO: Add homeConfigurations for standalone home-manager (Arch)
    };
}
