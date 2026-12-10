{
  nixConfig = {
    extra-substituters = [ "https://li-kai.cachix.org" ];
    extra-trusted-public-keys = [
      "li-kai.cachix.org-1:hT/YtROuqsBhfSx1YDcMrFxBbnZLoyu+WA1CnhiUgWM="
    ];
  };

  description = "Development environment for rust-lints dylint library";

  inputs = {
    fenix = {
      url = "github:nix-community/fenix/monthly";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    crane.url = "github:ipetkov/crane";
    hk.url = "github:jdx/hk/v1.46.0";
    hk.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      fenix,
      crane,
      hk,
    }:
    let
      cargoToml = builtins.fromTOML (builtins.readFile ./Cargo.toml);
      rustToolchainToml = builtins.fromTOML (builtins.readFile ./rust-toolchain);
      # Public compatibility metadata for downstream consumers.
      dylintVersion =
        let dep = cargoToml.dependencies.dylint_linting;
        in nixpkgs.lib.removePrefix "=" (if builtins.isString dep then dep else dep.version);
      clippyRev = cargoToml.dependencies.clippy_utils.rev;
      mkSystem =
        system:
        let
          pkgs = import nixpkgs { localSystem = system; };
          renderTemplate =
            path: vars:
            builtins.replaceStrings
              (map (name: "@${name}@") (builtins.attrNames vars))
              (builtins.attrValues vars)
              (builtins.readFile path);

          # Parse channel from rust-toolchain to avoid duplicating the nightly date.
          toolchain = rec {
            channel = rustToolchainToml.toolchain.channel;
            sha256 = "sha256-wBCNU5N9ftXKTMzvUW3xolIXmK5Z/93SdAxK1sMRDxQ=";
            target = pkgs.stdenv.hostPlatform.rust.rustcTarget;
            # RUSTUP_TOOLCHAIN must include the target triple for dylint's parse_toolchain()
            full = "${channel}-${target}";
            components = [
              "cargo"
              "clippy"
              "rust-src"
              "rust-std"
              "rustc"
              "rustfmt"
              "rustc-dev"
            ];
          };

          mkRustToolchain =
            {
              extraRustComponents ? [ ],
              extraRustTargets ? [ ],
            }:
            let
              fenixPkgs = fenix.packages.${system};
              components = pkgs.lib.unique (toolchain.components ++ extraRustComponents);
              # Build the host toolchain first, then layer target stdlibs with `combine`.
              hostToolchain = (fenixPkgs.fromToolchainName {
                name = toolchain.channel;
                sha256 = toolchain.sha256;
              }).withComponents components;
              targetStdlibs = map (
                t:
                (fenixPkgs.targets.${t}.fromToolchainName {
                  name = toolchain.channel;
                  sha256 = toolchain.sha256;
                }).rust-std
              ) extraRustTargets;
            in
            (fenixPkgs.combine ([ hostToolchain ] ++ targetStdlibs)).overrideAttrs (
              old:
              # rustc-dev ships its own librustc_driver under lib/rustlib, and
              # fenix leaves that copy unable to find libLLVM. Cargo puts that
              # directory on LD_LIBRARY_PATH for build scripts, so a rustc they
              # run loads the broken copy. Point it at the working one in lib.
              #
              # Linking against librustc_driver looks for libLLVM in the same
              # directory, where only the llvm-tools component installs it.
              pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
                buildCommand = old.buildCommand + ''
                  target_lib=$out/lib/rustlib/${toolchain.target}/lib
                  for copy in "$target_lib"/librustc_driver-*.so; do
                    working="$out/lib/$(basename "$copy")"
                    if [ ! -e "$working" ]; then
                      echo "ERROR: $copy has no counterpart in $out/lib" >&2
                      exit 1
                    fi
                    ln -sf "$working" "$copy"
                  done
                  for library in $out/lib/libLLVM*; do
                    ln -sf "$library" "$target_lib/"
                  done
                '';
              }
            );

          rustToolchain = mkRustToolchain { };

          dylintMeta = {
            version = dylintVersion;
            inherit toolchain;
          };

          # Shim that satisfies dylint's `rustup which <tool>` calls using
          # the nix-managed toolchain instead of a real rustup installation.
          rustupShim = pkgs.writeShellScriptBin "rustup" (
            renderTemplate ./nix/rustup-shim.sh {
              TOOLCHAIN_FULL = toolchain.full;
            }
          );

          # ---------------------------------------------------------------------------
          # Package build: dylib + driver for consumers
          # ---------------------------------------------------------------------------

          # Crane lib configured to use the fenix nightly toolchain.
          craneLib = (crane.mkLib pkgs).overrideToolchain rustToolchain;

          # Filtered source used by both vendoring and the cdylib build.
          cargoSrc = craneLib.cleanCargoSource ./.;

          darwinInputs = pkgs.lib.optionals pkgs.stdenv.isDarwin [ pkgs.libiconv ];

          # dylint-link: linker wrapper that tags output with @toolchain suffix.
          # Stable Rust suffices; no rustc_private APIs needed.
          dylintLink = pkgs.rustPlatform.buildRustPackage {
            pname = "dylint-link";
            version = dylintVersion;
            src = pkgs.fetchCrate {
              pname = "dylint-link";
              version = dylintVersion;
              hash = "sha256-I2DdWEZTL+WY++OIE11Ej7liwlXzwvC+5T0vOBk+dfc=";
            };
            cargoHash = "sha256-5IJP3ZwCqOcyM3RKVU9Terc9LSheCcS5BMNimuLb7AE=";
            # The only test sets the linker in Cargo's config and expects the
            # build to use it. Nixpkgs sets the linker by environment variable,
            # which wins over config, so the test cannot pass here.
            doCheck = false;
          };

          # Wrapper that injects RUSTUP_TOOLCHAIN when the nix-built dylint-link runs.
          # Used in both the cdylib package build and the dev shell.
          dylintLinkWrapper = pkgs.writeShellScriptBin "dylint-link" ''
            export RUSTUP_TOOLCHAIN="''${RUSTUP_TOOLCHAIN:-${toolchain.full}}"
            exec ${dylintLink}/bin/dylint-link "$@"
          '';

          # Note: cargo-dylint is not packaged as a Nix derivation because its
          # transitive dep `dylint` has a build.rs that expects a `../driver`
          # sibling directory, which doesn't exist when building from crates.io.
          # Instead it's installed via `cargo install` in the shell hook.

          # Custom rustPlatform backed by the fenix nightly toolchain.
          # Required for dylint-driver, which links against rustc_driver from the sysroot.
          rustPlatformNightly = pkgs.makeRustPlatform {
            rustc = rustToolchain;
            cargo = rustToolchain;
          };

          # Prefetched clippy source at the commit matching our nightly toolchain.
          # The dylint_driver build script clones rust-clippy to extract extra
          # symbols from clippy_utils/src/sym.rs. Since Nix builds have no network
          # access, we prefetch the source and provide a git wrapper that serves
          # it locally. The rev is derived from Cargo.toml so there's one source of truth.
          clippySrc = pkgs.fetchFromGitHub {
            owner = "rust-lang";
            repo = "rust-clippy";
            rev = clippyRev;
            hash = "sha256-MtsLpMPbOneI5kDFYIrtM951EAyXPm26kTJN0J14qJw=";
          };

          # Git wrapper that intercepts clone/checkout of rust-clippy and serves
          # from the prefetched source instead. All other git operations pass through.
          gitClippyWrapper = pkgs.writeShellScriptBin "git" (
            renderTemplate ./nix/git-clippy-wrapper.sh {
              GREP = "${pkgs.gnugrep}/bin/grep";
              REAL_GIT = "${pkgs.git}/bin/git";
              CLIPPY_SRC = toString clippySrc;
              TOOLCHAIN_CHANNEL = toolchain.channel;
            }
          );

          # dylint-driver: the rustc driver binary shipped to consumers.
          # The binary doesn't exist in any published crate — cargo-dylint synthesizes
          # it at runtime from a generated project that wraps the dylint_driver library.
          # We replicate that here with nix/dylint-driver/.
          # The -rpath bakes in the sysroot so consumers don't need the nightly
          # toolchain locally. The rustToolchain store path becomes a closure
          # dependency automatically, so Nix pulls it from fenix.cachix.org.
          dylintDriver = rustPlatformNightly.buildRustPackage {
            pname = "dylint-driver";
            version = dylintVersion;
            src = ./nix/dylint-driver;
            cargoLock.lockFile = ./nix/dylint-driver/Cargo.lock;
            nativeBuildInputs = [ pkgs.pkg-config rustupShim gitClippyWrapper ];
            buildInputs = [ pkgs.openssl pkgs.zlib ] ++ darwinInputs;
            RUSTUP_TOOLCHAIN = toolchain.full;
            RUSTFLAGS =
              if pkgs.stdenv.isDarwin
              then "-C link-arg=-rpath -C link-arg=${rustToolchain}/lib"
              else "-C link-arg=-Wl,-rpath,${rustToolchain}/lib";
            meta.mainProgram = "dylint-driver";
          };

          # Vendor deps with a workaround for the clippy git dep: its test crates
          # reference a README.md that doesn't exist, which breaks `cargo package`
          # during crane's vendoring step.
          cargoVendorDir = craneLib.vendorCargoDeps {
            src = cargoSrc;
            overrideVendorGitCheckout = _ps: drv:
              drv.overrideAttrs (_old: {
                postPatch = (_old.postPatch or "") + ''
                  for dir in tests/ui-cargo/cargo_common_metadata/pass \
                             tests/ui-cargo/cargo_common_metadata/fail; do
                    if [ -d "$dir" ] && [ -f "$dir/Cargo.toml" ] && [ ! -f "$dir/README.md" ]; then
                      touch "$dir/README.md"
                    fi
                  done
                '';
              });
          };

          # Build rust-lints as a cdylib using crane + the nix-built dylint-link.
          # .cargo/config.toml sets linker = "dylint-link" per target triple.
          #
          # Note: crane's buildDepsOnly is intentionally not used here.
          # The vendored `dylint` crate (transitive dev-dep via dylint_testing)
          # has a build.rs that expects a `../driver` sibling directory, which
          # doesn't exist in crane's isolated vendor layout. Patching the vendor
          # dir to add a stub works but adds complexity for little gain — we
          # publish infrequently and cachix handles consumer caching.
          # This matches the approach used by TheNeikos/nix-dylint.
          rustLintsLib = craneLib.buildPackage {
            pname = "rust-lints";
            src = cargoSrc;
            inherit cargoVendorDir;
            cargoArtifacts = null;
            cargoExtraArgs = "--lib";

            nativeBuildInputs = [ dylintLinkWrapper rustupShim ];
            buildInputs = [ pkgs.zlib ] ++ darwinInputs;

            RUSTUP_TOOLCHAIN = toolchain.full;

            # cdylib targets don't produce testable artifacts; skip cargo test.
            doCheck = false;

            # cargo install doesn't work for cdylib targets; copy the tagged dylib directly.
            installPhase = ''
              runHook preInstall
              mkdir -p $out/lib
              # Assert that dylint-link tagged the dylib with @toolchain in the filename.
              if ! ls target/release/librust_lints@*.* 1>/dev/null 2>&1; then
                echo "ERROR: No @toolchain-tagged dylib found in target/release/" >&2
                echo "Expected: librust_lints@${toolchain.full}.<ext>" >&2
                echo "Found:" >&2
                ls -la target/release/librust_lints* 2>&1 >&2 || true
                exit 1
              fi
              cp target/release/librust_lints@*.* $out/lib/
              runHook postInstall
            '';
          };

          # Combined package exposing both artifacts at the paths dylint expects:
          #   $out/lib/librust_lints@<toolchain>.<ext>    → cargo dylint --lib-path
          #   $out/drivers/<toolchain>/dylint-driver       → DYLINT_DRIVER_PATH
          rustLints = pkgs.symlinkJoin {
            name = "rust-lints";
            paths = [ rustLintsLib ];
            postBuild = ''
              mkdir -p $out/drivers/${toolchain.full}
              cp ${dylintDriver}/bin/dylint-driver $out/drivers/${toolchain.full}/
            '';
          };

          rustLintsLibFile = "${rustLints}/lib/librust_lints@${toolchain.full}${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";

          mkDevShell =
            {
              pkgs ? import nixpkgs { localSystem = system; },
              packages ? [ ],
              extraRustComponents ? [ ],
              extraRustTargets ? [ ],
              shellHook ? "",
              extraEnv ? { },
            }:
            let
              shellRustToolchain = mkRustToolchain {
                inherit extraRustComponents extraRustTargets;
              };
            in
            pkgs.mkShell (
              extraEnv
              // {
                name = "rust-lints-dev-environment";
                packages = [
                  shellRustToolchain
                  rustupShim
                ] ++ packages;
                # Dylint 6.4.0 deprecates DYLINT_LIBRARY_PATH; consumers pass
                # this file to `cargo dylint --lib-path`.
                RUST_LINTS_LIB = rustLintsLibFile;
                DYLINT_DRIVER_PATH = "${rustLints}/drivers";
                RUSTUP_TOOLCHAIN = toolchain.full;
                shellHook =
                  renderTemplate ./nix/cargo-dylint-shell-hook.sh {
                    RUST_TOOLCHAIN_BIN = "${shellRustToolchain}/bin";
                    RUSTUP_SHIM_BIN = "${rustupShim}/bin";
                    RUSTC_BIN = "${shellRustToolchain}/bin/rustc";
                    CARGO_BIN = "${shellRustToolchain}/bin/cargo";
                    DYLINT_VERSION = dylintVersion;
                  }
                + pkgs.lib.optionalString (shellHook != "") "\n${shellHook}\n";
              }
            );
        in
        {
          inherit dylintMeta mkDevShell rustLints;

          outputs = {
            packages.default = rustLints;

            devShells.default = mkDevShell {
              packages = [
                # Rust development tools
                pkgs.cargo-watch # Auto-rebuild on file changes
                pkgs.cargo-edit # cargo add/rm/upgrade commands
                pkgs.cargo-audit # Security vulnerability scanning
                fenix.packages.${system}.rust-analyzer # Rust language server
                pkgs.just # Command runner
                hk.packages.${system}.hk # Git hook runner (hk.pkl)

                # Development utilities
                pkgs.git
                pkgs.zlib

                # Wrapper for dylint-link that injects RUSTUP_TOOLCHAIN.
                # Needed when building this repo from source in the dev shell.
                dylintLinkWrapper
              ] ++ darwinInputs;
              extraEnv = {
                RUST_BACKTRACE = "1";
              };
              shellHook = ''
                # Evaluate hk.pkl with hk's built-in Rust evaluator (pklr) instead
                # of the pkl CLI, so the dev shell doesn't need to pull in pkl + a JDK.
                export HK_PKL_BACKEND=pklr

                # Install hk's git hooks (config-based on Git 2.54+, otherwise a
                # .git/hooks script). Idempotent, so re-run on every shell entry
                # to keep the hook in sync with hk.pkl.
                if git rev-parse --git-dir >/dev/null 2>&1 && [ -f hk.pkl ]; then
                  hk install >/dev/null 2>&1 && echo "git hooks installed via hk"
                fi
              '';
            };

            checks.dylint-version-compat = pkgs.runCommand "dylint-version-compat" { } ''
              [ "${dylintVersion}" = "${dylintMeta.version}" ]
              touch "$out"
            '';
          };
        };
    in
    flake-utils.lib.eachDefaultSystem (system: (mkSystem system).outputs)
    // {
      lib = {
        dylint = {
          version = dylintVersion;
          forSystem = system: (mkSystem system).dylintMeta;
        };
        mkDevShell =
          {
            pkgs,
            packages ? [ ],
            extraRustComponents ? [ ],
            extraRustTargets ? [ ],
            shellHook ? "",
            extraEnv ? { },
          }:
          (mkSystem pkgs.stdenv.hostPlatform.system).mkDevShell {
            inherit
              pkgs
              packages
              extraRustComponents
              extraRustTargets
              shellHook
              extraEnv
              ;
          };
      };
    };
}
