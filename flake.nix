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
      # Fixes a crash on optional pointers. Remove once zls has its own fix.
      patchedZls =
        system:
        zls.packages.${system}.zls.overrideAttrs (old: {
          postPatch = (old.postPatch or "") + ''
            sed -i '/maybe_dest_ptr_ty != .none and/{n;s/dest_ty, src_ty/maybe_dest_ptr_ty, maybe_src_ptr_ty/}' src/analyser/InternPool.zig
            grep -q 'arena, maybe_dest_ptr_ty, maybe_src_ptr_ty' src/analyser/InternPool.zig
          '';
        });
      # headers and library quill links against
      libraries = pkgs: [
        pkgs.llvmPackages_22.llvm.dev
        pkgs.llvmPackages_22.libclang.lib
        pkgs.llvmPackages_22.lld.lib
        pkgs.llvmPackages_22.lld.dev
        pkgs.zstd
        pkgs.zlib
      ];
    in
    {
      packages = forAllSystems (
        system: pkgs: rec {
          default = quill;

          quill = pkgs.stdenv.mkDerivation {
            pname = "quill";
            version = "0.0.0";
            src = ./.;
            nativeBuildInputs = [
              pkgs.zig_0_17
              pkgs.tree-sitter
              pkgs.pkg-config
            ];
            buildInputs = libraries pkgs;
            # the sandbox has no program to find it from, and quill gives it to what it builds
            zigBuildFlags = [ "-Ddynamic-linker=${pkgs.stdenv.cc.bintools.dynamicLinker}" ];
            meta.mainProgram = "quill";
          };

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
              (patchedZls system)
              pkgs.tree-sitter
              pkgs.nodejs
              pkgs.raylib
              pkgs.pkg-config
            ];
            buildInputs = libraries pkgs;
            # what `zig build` makes comes before an installed quill
            shellHook = ''
              export PATH="$PWD/zig-out/bin:$PATH"
            '';
          };
        }
      );

    };
}
