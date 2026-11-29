{
  description = "Katalog build deps";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { nixpkgs, ... }:
    let pkgs = nixpkgs.legacyPackages.aarch64-darwin; in {
      # ponytail: NoCC on purpose — Xcode (swift, xcodebuild, codesign, cc) comes
      # from the system; nix's clang/SDK would shadow it and break the app build.
      devShells.aarch64-darwin.default = pkgs.mkShellNoCC {
        packages = with pkgs; [ cargo rustc clippy rustfmt gh ];
      };
    };
}
