{
  description = "Example offline flake target configuration (Determinate Nix)";

  inputs = {
    # Name the branch. A bare "nixpkgs" resolves through the flake registry,
    # which can point somewhere else.
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # Determinate Nix pinned to major version 3.
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/3";

    # disko partitions the disk that disko.nix declares.
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      determinate,
      disko,
      ...
    }:
    {
      # The offline installer auto-selects this attribute: it uses the sole
      # nixosConfigurations entry if there is exactly one, otherwise it looks
      # for one named "nixos". Keep a single entry (or name it "nixos").
      nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          # Determinate Nix (patched daemon/binary + determinate-nixd). This is
          # what makes the installed system run Determinate Nix rather than
          # upstream Nix.
          determinate.nixosModules.default
          disko.nixosModules.disko
          ./disko.nix
          ./configuration.nix
        ];
      };
    };
}
