{
  description = "honcho – memory infrastructure for stateful agents";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.05";
    flake-utils.url = "github:numtide/flake-utils";
  };
  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        python = pkgs.python311;

        # PostgreSQL 16 with pgvector extension bundled in
        postgresql = pkgs.postgresql_16.withPackages (ps: [ ps.pgvector ]);
      in
      {
        devShells.default = pkgs.mkShell {
          name = "honcho";
          packages = [
            python
            pkgs.uv
            postgresql
            pkgs.libpq
            pkgs.gcc
            pkgs.gnumake
            pkgs.pkg-config
            pkgs.rustc
            pkgs.cargo
            pkgs.cmake
            pkgs.arrow-cpp
            pkgs.openblas
            pkgs.openssl
            pkgs.git
            pkgs.curl
            pkgs.go-task # task runner
          ];
          env = {
            UV_PYTHON = "${python}/bin/python3.11";
            PKG_CONFIG_PATH = pkgs.lib.makeSearchPath "lib/pkgconfig" [
              pkgs.libpq
              pkgs.openssl.dev
              pkgs.openblas
            ];
            LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [
              pkgs.libpq
              pkgs.openssl
              pkgs.openblas
              pkgs.stdenv.cc.cc.lib
            ];
            # Keep pg data local to the repo checkout
            PGDATA = "./pgdata";
            PGHOST = "127.0.0.1";
            PGPORT = "5432";
            PGUSER = "postgres";
            PGDATABASE = "honcho";
          };
          shellHook = ''
            echo "honcho devShell (Python 3.11 + uv + pgvector)"
            echo ""
            echo "First time:  task setup"
            echo "Start all:   task up"
            echo "Stop all:    task down"
            echo ""
          '';
        };
      }
    );
}
