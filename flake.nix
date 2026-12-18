{
  description = "quill - a language with a compile-time effect system";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    zls.url = "github:zigtools/zls/0.17.0";
  };

  outputs =
    {
      self,
      nixpkgs,
      zls,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
      grammarVersion =
        (builtins.fromJSON (builtins.readFile ./tree_sitter_quill/tree-sitter.json)).metadata.version;
    in
    {
      packages = forAllSystems (
        system: pkgs: rec {
          tree-sitter-quill = pkgs.tree-sitter.buildGrammar {
            language = "quill";
            version = grammarVersion;
            src = ./tree_sitter_quill;
            generate = true;
          };

          quill-nvim = pkgs.vimUtils.buildVimPlugin {
            pname = "quill-nvim";
            version = grammarVersion;
            src = ./editors/nvim;
            postInstall = ''
              mkdir -p $out/parser $out/queries/quill
              cp ${tree-sitter-quill}/parser $out/parser/quill.so
              cp ${tree-sitter-quill}/queries/*.scm $out/queries/quill/
            '';
          };
        }
      );

      devShells = forAllSystems (
        system: pkgs: {
          default = pkgs.mkShell {
            packages = [
              pkgs.zig_0_17
              zls.packages.${system}.zls
              pkgs.tree-sitter
              pkgs.nodejs
              pkgs.raylib
              pkgs.pkg-config
            ];
            # headers and library quill links against
            buildInputs = [
              pkgs.llvmPackages_22.llvm.dev
              pkgs.llvmPackages_22.libclang.lib
              pkgs.llvmPackages_22.lld.lib
              pkgs.llvmPackages_22.lld.dev
              pkgs.zstd
              pkgs.zlib
            ];
          };
        }
      );

    };
}
