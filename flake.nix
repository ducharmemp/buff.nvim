{
  description = "Chromium control from Neovim buffers";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      pluginFiles = lib.fileset.unions [
        (lib.fileset.fileFilter (file: file.hasExt "lua") ./lua)
        (lib.fileset.fileFilter (file: file.hasExt "lua") ./plugin)
        (lib.fileset.fileFilter (file: file.hasExt "txt") ./doc)
        ./README.md
      ];
      pluginSource = lib.fileset.toSource {
        root = ./.;
        fileset = pluginFiles;
      };
      testSource = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          pluginFiles
          (lib.fileset.fileFilter (file: file.hasExt "lua") ./tests)
          ./.busted
        ];
      };
      mkPlugin = pkgs: pkgs.vimUtils.buildVimPlugin {
        pname = "buff-nvim";
        version = self.shortRev or self.dirtyShortRev or "dev";
        src = pluginSource;
      };
      buffModule = { config, lib, pkgs, ... }:
        let cfg = config.plugins.buff;
        in {
          options.plugins.buff = {
            enable = lib.mkEnableOption "buff.nvim";
            package = lib.mkOption {
              type = lib.types.package;
              default = mkPlugin pkgs;
              description = "The buff.nvim package to install.";
            };
            settings = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
              description = "Options passed to require('buff').setup.";
            };
          };
          config = lib.mkIf cfg.enable {
            extraPlugins = [ cfg.package ];
            extraConfigLua = "require('buff').setup(${lib.generators.toLua { } cfg.settings})";
          };
        };
    in {
      packages = forAllSystems (pkgs: {
        buff-nvim = mkPlugin pkgs;
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.buff-nvim;
      });

      overlays.default = final: prev: {
        vimPlugins = prev.vimPlugins // { buff-nvim = mkPlugin final; };
      };

      nixvimModules = {
        buff = buffModule;
        default = buffModule;
      };

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [ pkgs.neovim pkgs.luajitPackages.busted pkgs.luajitPackages.nlua ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.chromium ];
        };
      });

      checks = forAllSystems (pkgs: {
        unit-tests = pkgs.runCommand "buff-unit-tests" {
          nativeBuildInputs = [ pkgs.neovim pkgs.luajitPackages.busted pkgs.luajitPackages.nlua ];
        } ''
          cp -r ${testSource} source
          chmod -R u+w source
          cd source
          export HOME="$TMPDIR/home"
          export XDG_CONFIG_HOME="$HOME/.config"
          export XDG_DATA_HOME="$HOME/.local/share"
          export XDG_STATE_HOME="$HOME/.local/state"
          export XDG_CACHE_HOME="$HOME/.cache"
          mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
          for spec in tests/*_spec.lua; do
            case "$spec" in tests/chromium_spec.lua) continue ;; esac
            busted "$spec"
          done
          touch "$out"
        '';
      });
    };
}
