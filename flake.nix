{
  description = "Rana, the implementation of the Ranuncula language, as a native command (Rust), and on the JVM and in the browser (Scala)";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz";
  # sbt-derivation (builds sbt projects with their dependencies fixed by a hash), taken as a source
  inputs.sbt-derivation = { url = "git+https://github.com/zaninime/sbt-derivation"; flake = false; };

  outputs = { self, nixpkgs, sbt-derivation }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      scalaVersion = builtins.head (builtins.match ''.*  val version = "([^"]*)".*''
        (builtins.readFile ./rana/shared/src/main/scala/rana/Driver.scala));
      rustVersion = builtins.head (builtins.match ''.*pub const VERSION: &str = "([^"]*)".*''
        (builtins.readFile ./rust/src/project.rs));
      sbtOf = pkgs: pkgs.sbt.override { jre = pkgs.jdk25_headless; };
      # one derivation for the dependencies (fixed output: update depsSha256 when they change; a build with a
      # wrong hash prints the right one), shared by the command and the browser build
      mkRana = pkgs: args: import "${sbt-derivation}/default.nix" ({
        inherit pkgs;
        version = scalaVersion;
        src = self;
        overrides = { sbt = sbtOf pkgs; };
        depsSha256 = "sha256-qhGpUJDOlrPzBeMI+vY2s8Zv0Wj5y1fOymw3pXIKdic=";
        depsWarmupCommand = "sbt ranaJVM/Runtime/fullClasspath ranaJS/fullLinkJS";
        nativeBuildInputs = [ pkgs.jdk25_headless ];
      } // args);
    in
    {
      packages = forAllSystems (pkgs: rec {
        # the command, from the Rust version. The source is the whole repository: the prelude is in rana/
        rana = pkgs.rustPlatform.buildRustPackage {
          pname = "rana";
          version = rustVersion;
          src = self;
          cargoRoot = "rust";
          buildAndTestSubdir = "rust";
          cargoLock.lockFile = ./rust/Cargo.lock;
          cargoBuildFlags = [ "-p" "rana-cli" "--bin" "rana" ];
          # the tests of the crates are run by .github/workflows/native.yml
          doCheck = false;
          doInstallCheck = true;
          installCheckPhase = ''
            $out/bin/rana --version
            $out/bin/rana run tests/programs/07-effect-ask.rana > out.txt
            diff out.txt tests/programs/07-effect-ask.out
          '';
          meta = {
            description = "Rana, the implementation of the Ranuncula language";
            mainProgram = "rana";
          };
        };
        # the Scala version: the bundle of its releases (tools/dist-jvm.sh), with its jlink runtime and AOT cache
        rana-scala = mkRana pkgs {
          pname = "rana-scala";
          buildPhase = ''
            runHook preBuild
            patchShebangs tools
            # the Worker runtime of `rana bundle --target workers` (lib/workers) is made from the browser build
            sbt ranaJS/fullLinkJS
            WASM_OPT=${pkgs.binaryen}/bin/wasm-opt tools/dist-browser.sh target/browser-dist
            ${pkgs.nodejs_24}/bin/node tools/dist-workers.mjs
            RANA_JAR_MTIME=1 tools/dist-jvm.sh --bundle
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp -a dist/rana-*/. $out/
            runHook postInstall
          '';
          # the fixup shrinks the rpaths of the jlink runtime (so the closure does not hold the whole JDK) and
          # leaves the jars as they are; the AOT cache checks them and the store sets their times to 1
          # (RANA_JAR_MTIME above)
          doInstallCheck = true;
          installCheckPhase = ''
            $out/bin/rana --version
            $out/bin/rana run tests/programs/07-effect-ask.rana > out.txt
            diff out.txt tests/programs/07-effect-ask.out
          '';
          meta = {
            description = "Rana, the implementation of the Ranuncula language (JVM)";
            mainProgram = "rana";
          };
        };
        # the browser build of the Scala version in the form of a release: rana.js, rana_web.js, code-*.wasm
        browser = mkRana pkgs {
          pname = "rana-browser";
          buildPhase = ''
            runHook preBuild
            patchShebangs tools
            sbt ranaJS/fullLinkJS
            WASM_OPT=${pkgs.binaryen}/bin/wasm-opt tools/dist-browser.sh dist/browser
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            cp -r dist/browser $out
            runHook postInstall
          '';
        };
        default = rana;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.jdk25
            (sbtOf pkgs)
            # the browser build needs Node.js 24.15 or later (exnref and js-string builtins)
            pkgs.nodejs_24
            pkgs.binaryen
            pkgs.python3
            pkgs.cargo
            pkgs.rustc
            pkgs.clippy
          ];
        };
      });
    };
}
