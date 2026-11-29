{
  description = "Jason's NixOS laptop configurations";

  inputs = {
    # Keep laptop systems on the current stable release. Individual hosts
    # can still select linuxPackages_latest for recently released hardware.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    # Eden and Brave Origin develop faster than the stable NixOS release
    # cadence. Keep only these packages on nixpkgs-unstable; update-system.sh
    # advances and verifies the pin before switching the system.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Temporary Linux package source for the official ChatGPT desktop preview.
    # Drop this input once NixOS/nixpkgs#551713 reaches nixos-26.05 and use
    # pkgs.chatgpt directly; that attribute is currently the macOS-only app.
    # Fixed commit: change this URL deliberately; flake update cannot advance it.
    chatgpt-nixpkgs.url = "github:Moraxyc/nixpkgs/340fc2755c92977c6f56108b0c982f76dfd184c0";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Home Manager's master branch tracks nixos-unstable. Hosts that opt into
    # nixpkgs-unstable as their system package set pair with this instead of
    # the release branch, so Home Manager modules match the NixOS modules.
    home-manager-unstable = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Prebuilt executable index used by comma for running ad-hoc commands.
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # RetroDECK is intentionally distributed as a Flatpak. This module keeps
    # that one external application declarative without treating every Flatpak
    # installed by hand as NixOS-owned state.
    # Fixed release tag: select a new tag here when upgrading the module.
    nix-flatpak.url = "github:gmodena/nix-flatpak/v0.7.0";

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # Polished Hyprland shell with a native Home Manager module. It follows
    # the system package set so Hyprland, Quickshell, and portals stay aligned.
    caelestia-shell = {
      url = "github:caelestia-dots/shell";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Omarchy desktop with its upstream package pins, isolated from stable profiles.
    nixarchy.url = "github:olafkfreund/nixarchy/ffc74293d3b31087c802d4e3b7d58f2a933834f1";

    nixos-hardware.url = "github:NixOS/nixos-hardware/master";

    # AI CLIs come from dedicated, independently pinned flakes because they
    # generally package vendor releases sooner than nixpkgs-unstable.
    # Deliberately no nixpkgs follows (self-contained per upstream docs) and
    # no cachix substituter (local "build" is just fetch + patchelf).
    # Update independently of nixpkgs:
    #   nix flake update claude-code-nix codex-cli-nix
    claude-code-nix.url = "github:sadjow/claude-code-nix";
    codex-cli-nix.url = "github:sadjow/codex-cli-nix";
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      home-manager,
      nixos-hardware,
      ...
    }:
    let
      system = "x86_64-linux";
      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.${system};

      mkHost =
        {
          hostname,
          desktop,
          profile ? hostname,
          username ? "jason",
          homeModule ? ./home/jason/home.nix,
          nixpkgsInput ? nixpkgs,
          homeManagerInput ? home-manager,
          # Per-host modules: nixos-hardware profile, fingerprint reader,
          # and the desktop choice (one reusable profile per laptop desktop,
          # one desktop per VM guest).
          extraModules ? [ ],
        }:
        nixpkgsInput.lib.nixosSystem {
          inherit system;
          specialArgs = {
            inherit
              inputs
              username
              hostname
              desktop
              profile
              ;
          };
          modules = extraModules ++ [
            ./modules/nixos/base.nix
            ./modules/nixos/brave-origin.nix
            ./modules/nixos/backup.nix
            ./modules/nixos/containers.nix
            ./hosts/${hostname}/configuration.nix
            inputs.nix-index-database.nixosModules.default
            homeManagerInput.nixosModules.home-manager
            {
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.backupFileExtension = "hm-backup";
              home-manager.extraSpecialArgs = {
                inherit
                  inputs
                  username
                  hostname
                  desktop
                  ;
              };
              home-manager.users.${username} = import homeModule;
            }
          ];
        };

      mkLaptopHost =
        {
          hostname,
          desktop,
          desktopModule,
          profile ? hostname,
          username ? "jason",
          homeModule ? ./home/jason/home.nix,
          nixpkgsInput ? nixpkgs,
          homeManagerInput ? home-manager,
          extraModules ? [ ],
        }:
        mkHost {
          inherit
            hostname
            desktop
            profile
            username
            homeModule
            nixpkgsInput
            homeManagerInput
            ;
          extraModules = [
            ./modules/nixos/laptop.nix
            ./modules/nixos/virtualization-host.nix
            ./modules/nixos/workstation-apps.nix
            ./modules/nixos/k8s.nix
            inputs.nix-flatpak.nixosModules.nix-flatpak
            ./modules/nixos/emulation.nix
            ./modules/nixos/desktop-state.nix
            desktopModule
          ]
          ++ extraModules;
        };

      # QEMU/KVM guests run under virt-manager on the laptops — one VM per
      # desktop environment, because desktops sharing an install (or a
      # $HOME) contaminate each other's cursors, fonts, and settings.
      # Guests are desktop test beds, so they default to nixos-unstable with
      # Home Manager master; the laptops stay on the stable release.
      mkVmHost =
        {
          hostname,
          desktop,
          desktopModule,
          profile ? hostname,
          nixpkgsInput ? inputs.nixpkgs-unstable,
          homeManagerInput ? inputs.home-manager-unstable,
        }:
        mkHost {
          inherit
            hostname
            desktop
            profile
            nixpkgsInput
            homeManagerInput
            ;
          extraModules = [
            ./modules/nixos/vm-guest.nix
            { jbrake.spiceSessionWorkaround.enable = true; }
            desktopModule
          ];
        };

      laptopDesktopModules = {
        plasma = ./modules/nixos/desktop-plasma.nix;
        gnome = ./modules/nixos/desktop-gnome-laptop.nix;
        cinnamon = ./modules/nixos/desktop-cinnamon-laptop.nix;
        cosmic = ./modules/nixos/desktop-cosmic-laptop.nix;
        hyprland = ./modules/nixos/desktop-hyprland-caelestia.nix;
      };

      mkFrameworkLaptopProfiles =
        {
          hostname,
          hardwareModule,
          enableBackup ? false,
          enableNixarchy ? false,
        }:
        let
          commonExtraModules = [
            hardwareModule
            ./modules/nixos/fingerprint.nix
          ]
          ++ lib.optional enableBackup {
            jbrake.resticBackup = {
              enable = true;
              nasUser = "restic-jason";
              nasShare = "restic-jason";
            };
          };
        in
        (lib.mapAttrs' (
          desktop: desktopModule:
          let
            profile = if desktop == "plasma" then hostname else "${hostname}-${desktop}";
          in
          lib.nameValuePair profile (mkLaptopHost {
            inherit
              hostname
              desktop
              profile
              desktopModule
              ;
            extraModules = commonExtraModules;
          })
        ) laptopDesktopModules)
        // lib.optionalAttrs enableNixarchy {
          "${hostname}-nixarchy" = mkLaptopHost {
            inherit hostname;
            profile = "${hostname}-nixarchy";
            desktop = "nixarchy";
            desktopModule = ./modules/nixos/desktop-nixarchy-laptop.nix;
            nixpkgsInput = inputs.nixarchy.inputs.nixpkgs;
            homeManagerInput = inputs.nixarchy.inputs.home-manager;
            extraModules = commonExtraModules;
          };
        };
    in
    {
      nixosConfigurations =
        (mkFrameworkLaptopProfiles {
          hostname = "framework-amd-ai-300";
          hardwareModule = "${nixos-hardware}/framework/13-inch/amd-ai-300-series";
          enableBackup = true;
        })
        // (mkFrameworkLaptopProfiles {
          hostname = "framework-intel-core-ultra";
          hardwareModule = "${nixos-hardware}/framework/13-inch/intel-core-ultra-series3";
          enableBackup = true;
          enableNixarchy = true;
        })
        // {
          # Plasma, the laptops' standard desktop, keeps the historical guest
          # name; the other desktops get vm-<desktop>.
          qemu-vm = mkVmHost {
            hostname = "qemu-vm";
            desktop = "plasma";
            desktopModule = ./modules/nixos/desktop-plasma-vm.nix;
          };

          vm-gnome = mkVmHost {
            hostname = "vm-gnome";
            desktop = "gnome";
            desktopModule = ./modules/nixos/desktop-gnome.nix;
          };

          vm-cosmic = mkVmHost {
            hostname = "vm-cosmic";
            desktop = "cosmic";
            desktopModule = ./modules/nixos/desktop-cosmic.nix;
          };

          vm-hyprland = mkVmHost {
            hostname = "vm-hyprland";
            desktop = "hyprland";
            desktopModule = ./modules/nixos/desktop-hyprland.nix;
          };

          # The laptops' Hyprland rice: same Lua config and Caelestia shell.
          vm-hyprland-riced = mkVmHost {
            hostname = "vm-hyprland-riced";
            desktop = "hyprland";
            desktopModule = ./modules/nixos/desktop-hyprland-caelestia.nix;
          };

          # Nixarchy pins its own (unstable) nixpkgs and Home Manager.
          vm-nixarchy = mkVmHost {
            hostname = "vm-nixarchy";
            desktop = "nixarchy";
            nixpkgsInput = inputs.nixarchy.inputs.nixpkgs;
            homeManagerInput = inputs.nixarchy.inputs.home-manager;
            desktopModule = ./modules/nixos/desktop-nixarchy.nix;
          };

          vm-cinnamon = mkVmHost {
            hostname = "vm-cinnamon";
            desktop = "cinnamon";
            desktopModule = ./modules/nixos/desktop-cinnamon.nix;
          };
        };

      formatter.${system} = pkgs.nixfmt-tree;

      # Local packages are exposed so standard update tooling can discover and
      # update their source versions and hashes.
      packages.${system}.tone3000 = pkgs.callPackage ./packages/tone3000.nix { };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = with pkgs; [
          deadnix
          fakeroot
          gitleaks
          lychee
          nix-update
          shellcheck
          statix
          # Tests run under Nix fakeroot; use its libc-compatible findmnt too.
          util-linux
        ];
      };

      # Build every laptop desktop role on deployed Intel hardware in CI. Nix
      # also evaluates all retained AMD and VM configurations during flake checks.
      checks.${system} =
        lib.mapAttrs' (
          desktop: _:
          let
            profile =
              if desktop == "plasma" then
                "framework-intel-core-ultra"
              else
                "framework-intel-core-ultra-${desktop}";
          in
          lib.nameValuePair profile self.nixosConfigurations.${profile}.config.system.build.toplevel
        ) laptopDesktopModules
        // {
          framework-intel-core-ultra-nixarchy =
            self.nixosConfigurations.framework-intel-core-ultra-nixarchy.config.system.build.toplevel;
          fingerprint-policies = import ./tests/fingerprint.nix {
            configurations = self.nixosConfigurations;
            inherit pkgs lib;
          };
          spice-workaround = import ./tests/spice.nix {
            configurations = self.nixosConfigurations;
            inherit pkgs lib;
          };
        };
    };
}
