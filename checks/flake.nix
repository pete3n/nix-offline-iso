{
  description = "Style tools for this repo's checks (nxs-treefmt and nxs-lint).";

  # A separate flake keeps these inputs out of the root lock, so people who
  # build ISOs never depend on the style tools. Every branch uses the same
  # tool versions, so a backport does not conflict over formatting.
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    nix-space = {
      url = "github:pete3n/nix-space";
      # The tools are plain packages. Skipping the flake skips its inputs.
      flake = false;
    };
  };

  outputs =
    { nixpkgs, nix-space, ... }:
    {
      packages = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config = { };
            overlays = [ ];
          };
          tools = import "${nix-space}/packages/cross-platform" { inherit pkgs; };
        in
        {
          treefmt = tools.nxs-treefmt;
          lint = tools.nxs-lint;
        }
      );
    };
}
