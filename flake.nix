{
  description = "devsweep — Fast dev bloat scanner with rmlint-style cleanup script";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};

        devsweep = pkgs.buildNimPackage {
          pname = "devsweep";
          version = "0.1.0";
          src = ./.;
          nimFlags = [ "--threads:on" "-d:release" "--opt:speed" ];
          lockFile = ./lock.json;
        };
      in
      {
        packages = {
          devsweep = devsweep;
          default = devsweep;
        };

        apps = {
          devsweep = flake-utils.lib.mkApp { drv = devsweep; };
          default = flake-utils.lib.mkApp { drv = devsweep; };
        };

        devShells.default = pkgs.mkShell {
          buildInputs = [
            pkgs.nim
            pkgs.nimble
          ];

          shellHook = ''
            echo "devsweep dev shell"
            echo "  nim    $(nim --version 2>&1 | head -1)"
            echo "  nimble $(nimble --version 2>&1 | head -1)"
            echo ""
            echo "Commands:"
            echo "  nimble build    Build the project"
            echo "  nimble run      Build and run"
            echo "  nix build       Build via Nix"
          '';
        };
      }
    ) // {
      overlays.default = final: prev: {
        devsweep = self.packages.${prev.system}.devsweep;
      };
    };
}
