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
              # `wedding tunnel prod` and the commands given `prod` run these as children.
              pkgs.awscli2
              pkgs.ssm-session-manager-plugin
            ];

            # Development values only. Production's come from Parameter Store, through
            # `wedding-release sync-env`. None is a secret: the development cluster lets in only
            # this machine, and its owner, `wedding`, with no password at all.
            #
            # The server and the operator commands connect as `wedding_app`, which reads and
            # writes the app's rows and nothing else; `wedding query` as `wedding_query`. The
            # schema's owner, whom only `wedding dev-db`, `migrate`, `dev`'s cluster check and the
            # tests' set-up use, is in DATABASE_OWNER_URL.
            DATABASE_URL = "postgresql://wedding_app:dev-only-app-password-not-a-secret@localhost:54329/wedding?sslmode=verify-full";
            DATABASE_OWNER_URL = "postgresql://wedding@localhost:54329/wedding?sslmode=verify-full";
            DATABASE_APP_PASSWORD = "dev-only-app-password-not-a-secret";
            DATABASE_QUERY_PASSWORD = "dev-only-query-password-not-a-secret";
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
