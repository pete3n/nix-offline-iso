{
  description = "NixOS installer ISO builder for offline and proxied installs.";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/3";

    target-nixos-cli-offline.url = "path:./variants/nixos-cli-offline/configs/flake";
    target-nixos-graphical-offline.url = "path:./variants/nixos-graphical-offline/configs/flake";
    target-determinate-cli-offline.url = "path:./variants/determinate-cli-offline/configs/flake";
  };

  outputs =
    {
      self,
      nixpkgs,
      determinate,
      ...
    }@inputs:
    let
      shared = import ./nix/lib.nix {
        inherit nixpkgs;
        builderSource = self.outPath;
      };

      # Instantiate ISO variant.
      variantsFor = system: {
        nixos-cli-offline = import ./variants/nixos-cli-offline/iso.nix {
          inherit nixpkgs shared system;
          targetFlake = inputs.target-nixos-cli-offline;
        };
        nixos-graphical-offline = import ./variants/nixos-graphical-offline/iso.nix {
          inherit nixpkgs shared system;
          targetFlake = inputs.target-nixos-graphical-offline;
        };
        determinate-cli-offline = import ./variants/determinate-cli-offline/iso.nix {
          inherit
            nixpkgs
            determinate
            shared
            system
            ;
          targetFlake = inputs.target-determinate-cli-offline;
        };
        determinate-cli-proxied = import ./variants/determinate-cli-proxied/iso.nix {
          inherit
            nixpkgs
            determinate
            shared
            system
            ;
        };
        nixos-graphical-proxied = import ./variants/nixos-graphical-proxied/iso.nix {
          inherit nixpkgs shared system;
        };
      };
    in
    {
      packages = shared.forAllSystems (
        system:
        let
          variants = variantsFor system;
        in
        {
          installer-iso-nixos-cli-offline = variants.nixos-cli-offline.isos.flake;
          installer-iso-nixos-cli-offline-slim = variants.nixos-cli-offline.isos.flake-slim;
          installer-iso-nixos-cli-offline-channels = variants.nixos-cli-offline.isos.channels;
          installer-iso-nixos-cli-offline-channels-slim = variants.nixos-cli-offline.isos.channels-slim;
          installer-iso-nixos-graphical-offline = variants.nixos-graphical-offline.isos.flake;
          installer-iso-nixos-graphical-offline-slim = variants.nixos-graphical-offline.isos.flake-slim;
          installer-iso-nixos-graphical-offline-channels = variants.nixos-graphical-offline.isos.channels;
          installer-iso-nixos-graphical-offline-channels-slim =
            variants.nixos-graphical-offline.isos.channels-slim;
          installer-iso-determinate-cli-offline = variants.determinate-cli-offline.isos.flake;
          installer-iso-determinate-cli-offline-slim = variants.determinate-cli-offline.isos.flake-slim;
          installer-iso-determinate-cli-proxied = variants.determinate-cli-proxied.isos.proxied;
          installer-iso-nixos-graphical-proxied = variants.nixos-graphical-proxied.isos.proxied;
        }
      );

      # The installer systems behind the ISOs, for inspection and debugging:
      # nix eval .#nixosConfigurations.<variant>-<shape>-<system>.config...
      nixosConfigurations = nixpkgs.lib.mergeAttrsList (
        map (
          system:
          let
            variants = variantsFor system;
          in
          nixpkgs.lib.concatMapAttrs (
            variantName: variant:
            nixpkgs.lib.mapAttrs' (
              shapeName: installerConfig:
              nixpkgs.lib.nameValuePair "${variantName}-${shapeName}-${system}" installerConfig
            ) variant.configs
          ) variants
        ) shared.systems
      );
    };
}
