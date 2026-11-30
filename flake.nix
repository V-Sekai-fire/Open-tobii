{
  description =
    "Open-tobii — Tobii Eye Tracker 5 driver (Linux daemon stack) and the ttpbridge, cross-built for Windows with llvm-mingw (gnullvm)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, rust-overlay, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ (import rust-overlay) ];
        };
        inherit (pkgs) lib stdenv;

        # --- Rust toolchain --------------------------------------------------
        # Cargo.toml declares MSRV 1.88, but tract-onnx needs 1.91 and CI pins
        # the release container's toolchain; a recent stable satisfies all of
        # them. The two gnullvm targets are the Windows cross targets.
        windowsTargets = [
          "x86_64-pc-windows-gnullvm"
          "aarch64-pc-windows-gnullvm"
        ];
        rustToolchain = pkgs.rust-bin.stable.latest.default.override {
          extensions = [ "rust-src" "rustfmt" "clippy" ];
          targets = windowsTargets;
        };
        rustPlatform = pkgs.makeRustPlatform {
          cargo = rustToolchain;
          rustc = rustToolchain;
        };

        # --- llvm-mingw (x86_64 Linux host only) -----------------------------
        # The LLVM mingw-w64 toolchain: clang + lld + libc++ + libunwind, which
        # builds *-pc-windows-gnullvm binaries with no libgcc dependency. This
        # is the "llvm windows" path the bridge README documents; the prebuilt
        # upstream release is patched for the Nix runtime.
        llvm-mingw = pkgs.stdenvNoCC.mkDerivation {
          pname = "llvm-mingw";
          version = "20261117";
          src = pkgs.fetchzip {
            url =
              "https://github.com/mstorsjo/llvm-mingw/releases/download/20261117/llvm-mingw-20261117-ucrt-ubuntu-22.04-x86_64.tar.xz";
            hash = "sha256-FXURaEyTGy55hNnrTzQsPkxJSzDclT8bd11QAnn8Fn4=";
          };
          nativeBuildInputs = [ pkgs.autoPatchelfHook ];
          buildInputs = [
            (lib.getLib stdenv.cc.cc)
            pkgs.zlib
            pkgs.zstd
            pkgs.libxml2
            pkgs.ncurses
          ];
          # The tree carries Windows import libs and .dll stubs that are not
          # ELF; autoPatchelf skips them and the clang drivers find their own
          # runtime by rpath, so missing-dep scanning is advisory here.
          autoPatchelfIgnoreMissingDeps = true;
          dontStrip = true;
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp -a . $out/
            runHook postInstall
          '';
          meta.platforms = [ "x86_64-linux" ];
        };

        # Only x86_64 Linux hosts cross to Windows here (the fetched llvm-mingw
        # is the x86_64 Linux build). A darwin or aarch64 host enters the Linux
        # shell only; grab the matching llvm-mingw release by hand there.
        supportsWindows = stdenv.hostPlatform.isLinux && stdenv.hostPlatform.isx86_64;

        # Cargo env for a gnullvm target: clang as compiler and linker, llvm-ar
        # as archiver (mirrors crates/tobii-bridge/README.md). These steer both
        # the Rust link step and the `cc`-built vendored libusb.
        windowsCargoEnv = {
          CC_x86_64_pc_windows_gnullvm = "x86_64-w64-mingw32-clang";
          CXX_x86_64_pc_windows_gnullvm = "x86_64-w64-mingw32-clang++";
          AR_x86_64_pc_windows_gnullvm = "llvm-ar";
          CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER =
            "x86_64-w64-mingw32-clang";

          CC_aarch64_pc_windows_gnullvm = "aarch64-w64-mingw32-clang";
          CXX_aarch64_pc_windows_gnullvm = "aarch64-w64-mingw32-clang++";
          AR_aarch64_pc_windows_gnullvm = "llvm-ar";
          CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER =
            "aarch64-w64-mingw32-clang";
        };

        # --- Native (Linux) dependencies for the daemon stack ----------------
        linuxBuildInputs = [
          pkgs.libusb1 # tobii-usb / rusb
          pkgs.systemdLibs # libudev
          pkgs.openssl # ort-sys fetches ONNX Runtime over TLS at build time
        ] ++ lib.optionals stdenv.hostPlatform.isLinux [
          # tobii-calibrate: winit + softbuffer.
          pkgs.libxkbcommon
          pkgs.wayland
          pkgs.libGL
          pkgs.libx11
          pkgs.libxcursor
          pkgs.libxi
          pkgs.libxrandr
          pkgs.libxcb
        ];

        # winit/softbuffer dlopen these at run time, so a binary run from the
        # shell or a Nix-built one needs them on the library path.
        runtimeLibs = lib.optionals stdenv.hostPlatform.isLinux [
          pkgs.libxkbcommon
          pkgs.wayland
          pkgs.libGL
          pkgs.libx11
          pkgs.libxcursor
          pkgs.libxi
          pkgs.libxrandr
        ];

        # --- ttpbridge, cross-built for Windows (gnullvm) --------------------
        # Only the bridge is built for Windows (the daemon has no Windows
        # support). `vendored` compiles libusb from the crate's bundled source,
        # so nothing Windows-side is needed; windows-sys is pure Rust. The
        # bridge pulls in no ort/ONNX Runtime, so the build stays offline.
        # A plain derivation, not buildRustPackage: its cross path injects
        # `--target <host>` and would ignore our gnullvm target. cargoSetupHook
        # vendors the lockfile offline; we call cargo with the target directly.
        ttpbridgeWindows = { target, arch }:
          stdenv.mkDerivation ({
            pname = "ttpbridge-${target}";
            version = "0.6.0";
            src = self;
            cargoDeps = rustPlatform.importCargoLock { lockFile = ./Cargo.lock; };

            nativeBuildInputs =
              [ rustToolchain llvm-mingw rustPlatform.cargoSetupHook ];

            buildPhase = ''
              runHook preBuild
              cargo build --release --offline --target ${target} \
                -p ttpbridge --features vendored --bins
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              rel="target/${target}/release"
              cp "$rel/ttpbridge.exe" "$rel/ttpclient.exe" $out/bin/
              # llvm-mingw links libunwind dynamically; ship it beside the exe.
              cp ${llvm-mingw}/${arch}-w64-mingw32/bin/libunwind.dll $out/bin/
              runHook postInstall
            '';

            dontStrip = true; # the exes are PE; the Nix strip is for ELF

            meta = {
              description = "Tobii Eye Tracker 5 bridge for Windows (${target})";
              platforms = [ "x86_64-linux" ];
            };
          } // windowsCargoEnv);

        # --- The Linux daemon, as a reproducible package ---------------------
        # Built on the pure-Rust tract back-end so the build needs no network
        # (the default `ort` back-end downloads ONNX Runtime at build time, which
        # a sandboxed Nix build cannot do). For the full install — libtobii.so,
        # headers, udev rules and user units — use `make install` from the dev
        # shell instead; this package is the two runtime binaries.
        tobiidPackage = rustPlatform.buildRustPackage {
          pname = "open-tobii";
          version = "0.6.0";
          src = self;
          cargoLock.lockFile = ./Cargo.lock;

          nativeBuildInputs = [ pkgs.pkg-config pkgs.makeWrapper ];
          buildInputs = linuxBuildInputs;
          doCheck = false;

          cargoBuildFlags = [
            "--no-default-features"
            "--features"
            "head-pose-tract"
            "-p"
            "tobiid"
            "-p"
            "tobii-calibrate"
          ];

          # winit/softbuffer dlopen X11/Wayland/GL at run time.
          postFixup = ''
            wrapProgram $out/bin/tobii-calibrate \
              --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
          '';

          meta = {
            description = "Open-tobii daemon (tobiid) and calibration tool";
            platforms = [ "x86_64-linux" "aarch64-linux" ];
          };
        };

        # `cargo build -p ttpbridge ... --target x86_64-pc-windows-gnullvm` the
        # README way, plus the libunwind.dll copy, in one command.
        buildWinScript = pkgs.writeShellScriptBin "build-ttpbridge-win" ''
          set -euo pipefail
          target="''${1:-x86_64-pc-windows-gnullvm}"
          arch="''${target%%-*}"
          cargo build --release -p ttpbridge --features vendored --bins --target "$target"
          cp "${llvm-mingw}/$arch-w64-mingw32/bin/libunwind.dll" \
            "target/$target/release/" 2>/dev/null || true
          echo "built target/$target/release/ttpbridge.exe (+ ttpclient.exe, libunwind.dll)"
        '';

      in {
        # --- Dev shells ------------------------------------------------------
        devShells = {
          # Linux native: `make build`, `make check`, `make verify-abi`.
          default = pkgs.mkShell {
            packages = [ rustToolchain pkgs.pkg-config ]
              ++ linuxBuildInputs ++ [
                pkgs.gnumake
                pkgs.clang # make verify-abi compiles abi-smoke with $(CC)
                pkgs.cargo-about # packaging/build.sh writes THIRD_PARTY
                pkgs.desktop-file-utils
                pkgs.cacert
              ];
            env.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            shellHook = ''
              export LD_LIBRARY_PATH=${
                lib.makeLibraryPath runtimeLibs
              }''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
              echo "open-tobii — Linux dev shell. Try: make build  /  make check  /  make verify-abi"
            '';
          };
        } // lib.optionalAttrs supportsWindows {
          # Windows cross: gnullvm via llvm-mingw. The env vars make the plain
          # cargo command from the bridge README work as-is.
          windows = pkgs.mkShell ({
            packages = [ rustToolchain llvm-mingw pkgs.gnumake buildWinScript ];
            shellHook = ''
              echo "open-tobii — Windows cross shell (gnullvm via llvm-mingw ${llvm-mingw.version})"
              echo "  build-ttpbridge-win [x86_64-pc-windows-gnullvm|aarch64-pc-windows-gnullvm]"
              echo "  or: cargo build --release -p ttpbridge --features vendored --bins --target x86_64-pc-windows-gnullvm"
            '';
          } // windowsCargoEnv);
        };

        # --- Packages --------------------------------------------------------
        packages = lib.optionalAttrs stdenv.hostPlatform.isLinux {
          open-tobii = tobiidPackage;
          default = tobiidPackage;
        } // lib.optionalAttrs supportsWindows {
          ttpbridge-x86_64-windows = ttpbridgeWindows {
            target = "x86_64-pc-windows-gnullvm";
            arch = "x86_64";
          };
          ttpbridge-aarch64-windows = ttpbridgeWindows {
            target = "aarch64-pc-windows-gnullvm";
            arch = "aarch64";
          };
          inherit llvm-mingw;
        };

        formatter = pkgs.nixfmt;
      });
}
