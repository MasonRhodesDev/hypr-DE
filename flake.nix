{
  description = "Packaged Hyprland configuration for hypr-DE";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems =
        f:
        lib.genAttrs systems (
          system:
          f {
            pkgs = nixpkgs.legacyPackages.${system};
            packages = self.packages.${system};
          }
        );
      packagesFrom = pkgs: {
        hypr-de = pkgs.callPackage ./nix/hypr-de.nix { };
        hypr-de-gaming = pkgs.callPackage ./nix/hypr-de-gaming.nix { };
        hypr-de-scene = pkgs.callPackage ./nix/hypr-de-scene.nix { };
      };
    in
    {
      overlays.default = final: _prev: packagesFrom final;

      packages = forAllSystems ({ pkgs, packages }: packagesFrom pkgs // { default = packages.hypr-de; });

      checks = forAllSystems (
        { pkgs, packages }:
        {
          inherit (packages) hypr-de hypr-de-gaming hypr-de-scene;
        }
        // lib.filterAttrs (_: lib.isDerivation) (
          pkgs.callPackage ./nix/checks.nix { inherit (packages) hypr-de hypr-de-gaming hypr-de-scene; }
        )
      );

      devShells = forAllSystems (
        { pkgs, packages }:
        {
          default = pkgs.mkShell.override { inherit (pkgs.hyprland) stdenv; } {
            inputsFrom = [ packages.hypr-de-scene ];
            packages = with pkgs; [
              bubblewrap
              clang-tools
              file
              jq
              luajitPackages.luacheck
              nixfmt
              python3
              ruff
              shellcheck
            ];
          };
        }
      );

      formatter = forAllSystems ({ pkgs, ... }: pkgs.nixfmt);
    };
}
