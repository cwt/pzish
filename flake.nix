{
  description = "pzish — Portable Zig Shell (forked from rotkonetworks/zish)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      # Matches meta.platforms in nix/pzish.nix: Linux (reference runtime)
      # plus the cross-POSIX targets the shell and all feats build for.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
        "x86_64-freebsd"
        "x86_64-openbsd"
        "x86_64-netbsd"
      ];
      forAllSystems =
        f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: rec {
        # pzish: the lean base — core feats (utils + gf) staged beside the binary.
        pzish = pkgs.callPackage ./nix/pzish.nix { };
        # pzish-full: batteries included — the whole feat set staged, no gf needed.
        #   nix run github:cwt/pzish#pzish-full
        pzish-full = pkgs.callPackage ./nix/pzish.nix { featSet = "all"; };
        default = pzish;
      });

      # nix run github:cwt/pzish  (or #pzish-full for everything).
      # Both run the `pzish` binary — getExe resolves it via meta.mainProgram, so
      # there's no hard-coded /bin/pzish; pzish-full is the same binary with the
      # full feat set staged beside it.
      apps = forAllSystems (pkgs: rec {
        pzish = {
          type = "app";
          program = pkgs.lib.getExe self.packages.${pkgs.system}.pzish;
        };
        pzish-full = {
          type = "app";
          program = pkgs.lib.getExe self.packages.${pkgs.system}.pzish-full;
        };
        default = pzish;
      });

      # nix develop — Zig toolchain plus what tests/regress.sh needs.
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            zig
            zls
            bashInteractive # tests/regress.sh diffs against bash
            hyperfine # ./bench.sh
          ];
        };
      });

      # Adds pzish to environment.systemPackages and registers it in /etc/shells
      # so it can be set as a login shell.
      nixosModules.default =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          cfg = config.programs.pzish;
        in
        {
          options.programs.pzish = {
            enable = lib.mkEnableOption "the pzish shell";
            package = lib.mkOption {
              type = lib.types.package;
              default = self.packages.${pkgs.system}.pzish;
              description = "The pzish package to use.";
            };
          };

          config = lib.mkIf cfg.enable {
            environment.systemPackages = [ cfg.package ];
            environment.shells = [ (lib.getExe cfg.package) ];
          };
        };
    };
}
