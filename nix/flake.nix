{
  description = "Wedding";

  # The locked revision provides Zig 0.17.1 and PostgreSQL 18.7. Do not update
  # it without checking both versions again.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.zig
              pkgs.postgresql_18
              pkgs.openssl
              pkgs.pkg-config
            ];

            # Development values only. Production reads its own from Parameter Store.
            DATABASE_URL = "postgresql://wedding@localhost:54329/wedding?sslmode=verify-full";
            DATABASE_CA_FILE = ".dev/postgres/ca.crt";
            BASE_URL = "http://localhost:8080";
            COOKIE_SECURE = "false";
            MAILER = "log";
            SECRET_KEY = "6465762d6f6e6c792d7365637265742d6b65792d6e6f742d666f722d70726f64";

            # Puts the built `wedding` tool on PATH, so `wedding fuzz` works after `zig build`.
            shellHook = ''
              export PATH="$PWD/zig-out/bin:$PATH"
            '';
          };
        }
      );
    };
}
