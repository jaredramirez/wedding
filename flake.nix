{
  description = "Wedding";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      rocVersion = "0.1.0";

      # Roc publishes a prebuilt compiler per platform.
      rocReleases = {
        x86_64-linux = {
          platform = "linux_x86_64";
          sha256 = "1zbc6flm6m2wh19s77mzxl2wvbavciprlwq1f9ciigrdfqzy9ws0";
        };
        aarch64-linux = {
          platform = "linux_arm64";
          sha256 = "1cqaj24y81c3nm097cp0940z9izyvk3c6akrgqkz50gzynaqlaq5";
        };
        aarch64-darwin = {
          platform = "macos_apple_silicon";
          sha256 = "1fzhsjh72scicfr66jxw2zvvc6i28nfs49987gihl341b6hpq6px";
        };
      };

      forAllSystems = nixpkgs.lib.genAttrs (builtins.attrNames rocReleases);

      rocFor =
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          release = rocReleases.${system};
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "roc";
          version = rocVersion;
          src = pkgs.fetchurl {
            url = "https://github.com/roc-lang/roc/releases/download/${rocVersion}/roc-${release.platform}-${rocVersion}.tar.gz";
            inherit (release) sha256;
          };
          # The macOS tarball ships a sysroot next to the binary, so keep the
          # whole directory together.
          installPhase = ''
            mkdir -p $out/libexec/roc $out/bin
            cp -r . $out/libexec/roc
            chmod +x $out/libexec/roc/roc
            ln -s $out/libexec/roc/roc $out/bin/roc
          '';
          meta.mainProgram = "roc";
        };
    in
    {
      packages = forAllSystems (system: {
        roc = rocFor system;
      });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);

      devShells = forAllSystems (system: {
        default = nixpkgs.legacyPackages.${system}.mkShell {
          packages = [ (rocFor system) ];
        };
      });
    };
}
