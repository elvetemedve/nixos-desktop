{
  description = ''
    Patched Wine + PipeASIO, built for running VirtualDJ with the
    AlphaTheta/Pioneer DDJ-FLX10 controller.

    Six Wine patches (dropped once merged upstream — see patches/README.md).
    Three fix MIDI device identification and ASIO audio-endpoint
    identification, which VirtualDJ needs to auto-recognise the controller;
    the fourth fixes shell32 drive attributes, without which VirtualDJ's
    Local Music → Drives folder lists nothing; the fifth turns touchpad
    pinch into mouse-wheel notches, so pinch zooms the waveforms and BPM
    editor; the sixth forwards VirtualDJ's keep-the-display-on request to
    logind, so the screen does not lock while a set is played from the
    controller alone.
    Seventeen more patches, for the Wayland driver (touchpad scrolling and
    pinch, windows the application drags by itself, size rounding at
    fractional scales, popup placement, swaps on hidden windows,
    owned-window positions and stacking, and monitor names), are built into
    winewayland.so alone, one
    implementing IDXGIOutput::WaitForVBlank so VirtualDJ's frame limiter
    works, one of the two that let two Direct3D devices share a texture,
    and one which keeps a swapchain from reading the freed outputs of a
    factory the application has released, into dxgi.dll alone, three (the other of those two, one which keeps a
    fault VirtualDJ catches from leaving the wined3d lock held, and one for
    NV12 textures on the OpenGL renderer) into d3d11.dll alone, and
    one, which reports a monitor's own name, into win32u.so alone, and one
    which keeps a window drawn by another process on its offscreen path
    (DJ.Studio's main screen went black after the screen was off) into
    winex11.so alone, and one which keeps wineserver from reading a freed
    object when a job's process and the thread waiting on its completion
    port die together, into wineserver alone, and one which answers network-list lookups, so
    DJ.Studio can tell it is offline and use its cached interface, into
    ws2_32.dll alone, and wine-staging's swapchain fix, rebased, which
    keeps wined3d presenting from one back buffer (VirtualDJ's skin is
    corrupted otherwise), into wined3d.dll alone. All eight are swapped
    into the full build, so
    they do not need a full Wine rebuild of their own.
    `checks` runs tests of the calls VirtualDJ makes against this Wine, in
    the build sandbox (see patches/README.md, "Tests").
    PipeASIO (https://github.com/M0n7y5/pipeasio) provides a low-latency
    ASIO-to-PipeWire audio driver, built here against this same Wine so its
    winelib PE/unix split stays ABI-consistent with it.

    To move to a new Wine release, bump the `ref` on the `wine-src` input
    below — its version number is read from the checkout's own VERSION file,
    so there's nothing else to change. To move to a new PipeASIO release,
    bump the `ref` on `pipeasio-src`; the `pipeasio` derivation deliberately
    carries no separate `version` attribute, since PipeASIO's build exposes
    no machine-readable version marker to derive one from and the `ref`
    above is already the single source of truth. Either way, relock with
    `nix flake lock --update-input wine-src` (or `pipeasio-src`).
  '';

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    wine-src = {
      url = "github:wine-mirror/wine?ref=wine-11.23";
      flake = false;
    };

    pipeasio-src = {
      url = "github:M0n7y5/pipeasio?ref=v1.10.0";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, wine-src, pipeasio-src, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      # Wine's VERSION file reads "Wine version X.Y\n" — the one place this
      # flake's Wine version is declared; everywhere else reads it from here.
      wineVersion =
        builtins.head (builtins.match "Wine version ([0-9.]+)\n"
          (builtins.readFile "${wine-src}/VERSION"));

      wine-base = pkgs.wineWow64Packages.full.overrideAttrs (old: {
        version = wineVersion;
        src = wine-src;

        # `.full`, not `.staging`: Staging's patches are tightly coupled to
        # one upstream commit and likely break on a version bump.

        # nixpkgs' own device-paths patch is already applied in wine-src
        # past 11.0; drop it here so the version bump doesn't fail on it.
        patches = (builtins.filter
          (p: !(pkgs.lib.hasInfix "add-dll-accept-device-paths" (toString p)))
          old.patches) ++ [
          ./patches/winealsa-midi-deviceinterface.patch
          ./patches/winmm-midiinmessage-deviceid.patch
          ./patches/mmdevapi-deviceinterface-path.patch
          ./patches/shell32-drive-canrename.patch
          ./patches/winex11-pinch-to-wheel.patch
          ./patches/ntdll-execution-state-idle-inhibit.patch
        ];
      });

      # Patches that touch only winewayland.so, the Wayland driver's unix
      # half. They are kept out of wine-base's list so that adding or
      # changing one rebuilds that single module rather than all of Wine;
      # wine-base-patched below swaps the result in.
      winewaylandPatches = [
        ./patches/winewayland-smooth-scroll.patch
        ./patches/winewayland-app-move.patch
        ./patches/winewayland-fractional-size.patch
        ./patches/winewayland-placed-popups.patch
        ./patches/winewayland-pinch-to-wheel.patch
        ./patches/winewayland-swap-frame-timeout.patch
        ./patches/winewayland-subsurface-pointer.patch
        ./patches/winewayland-subsurface-stacking.patch
        ./patches/winewayland-grab-pointer.patch
        ./patches/winewayland-work-area-maximize.patch
        ./patches/winewayland-monitor-position.patch
        ./patches/winewayland-follow-output.patch
        ./patches/winewayland-popup-toplevel.patch
        ./patches/winewayland-scale-lock-order.patch
        ./patches/winewayland-fullscreen-retarget.patch
        ./patches/winewayland-monitor-edid.patch
      ./patches/winewayland-frame-wait-deadline.patch
      ];

      # winewayland.so alone, from wine-base's own source, patches,
      # dependencies and configure flags, plus winewaylandPatches. make is
      # asked for that one target, and the two unix libraries it links
      # against, ntdll.so and win32u.so, are copied in from wine-base and
      # marked up to date (-o) so make does not rebuild them from source.
      # Configure plus this one target take a few minutes, not the hour or
      # so of a full build.
      winewayland = wine-base.overrideAttrs (old: {
        name = "winewayland-${wineVersion}";
        patches = old.patches ++ winewaylandPatches;

        buildPhase = ''
          runHook preBuild
          cp ${wine-base}/lib/wine/x86_64-unix/ntdll.so dlls/ntdll/ntdll.so
          cp ${wine-base}/lib/wine/x86_64-unix/win32u.so dlls/win32u/win32u.so
          make -j$NIX_BUILD_CORES \
            -o dlls/ntdll/ntdll.so -o dlls/win32u/win32u.so \
            dlls/winewayland.drv/winewayland.so
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 dlls/winewayland.drv/winewayland.so \
            $out/lib/wine/x86_64-unix/winewayland.so
          runHook postInstall
        '';

        # nixpkgs' postInstall wraps bin/wine and links Gecko and Mono,
        # none of which this output has.
        postInstall = "";
      });

      # The same arrangement for dxgi.dll, a PE module: make builds that one
      # DLL, and the import libraries it links against on the way.
      dxgiPatches = [
        ./patches/dxgi-output-waitforvblank.patch
        ./patches/dxgi-shared-handle.patch
        ./patches/dxgi-swapchain-device-factory-output.patch
      ];

      dxgi = wine-base.overrideAttrs (old: {
        name = "wine-dxgi-${wineVersion}";
        patches = old.patches ++ dxgiPatches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES dlls/dxgi/x86_64-windows/dxgi.dll
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm644 dlls/dxgi/x86_64-windows/dxgi.dll \
            $out/lib/wine/x86_64-windows/dxgi.dll
          runHook postInstall
        '';

        postInstall = "";
      });

      # Patches that add tests and nothing else. They go into the test
      # executables below and never into a DLL, so a new or changed test
      # rebuilds no part of Wine.
      dxgiTestPatches = [
        ./patches/dxgi-tests-vdj.patch
      ];

      # dxgi_test.exe, Wine's dxgi tests plus dxgiTestPatches, built the
      # same way as dxgi.dll above. It is run against a Wine build by
      # mkWineTest further down.
      dxgi-tests = wine-base.overrideAttrs (old: {
        name = "wine-dxgi-tests-${wineVersion}";
        patches = old.patches ++ dxgiTestPatches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES dlls/dxgi/tests/x86_64-windows/dxgi_test.exe
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm644 dlls/dxgi/tests/x86_64-windows/dxgi_test.exe \
            $out/bin/dxgi_test.exe
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for d3d11.dll.
      d3d11Patches = [
        ./patches/d3d11-texture2d-initial-data-fault.patch
      ./patches/d3d11-shared-texture.patch
      ./patches/d3d11-nv12-planes.patch
      ];

      d3d11 = wine-base.overrideAttrs (old: {
        name = "wine-d3d11-${wineVersion}";
        patches = old.patches ++ d3d11Patches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES dlls/d3d11/x86_64-windows/d3d11.dll
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm644 dlls/d3d11/x86_64-windows/d3d11.dll \
            $out/lib/wine/x86_64-windows/d3d11.dll
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for win32u.so, a unix library like winewayland.so: ntdll.so,
      # which it links against, is copied in from wine-base.
      win32uPatches = [
        ./patches/win32u-monitor-device-string.patch
      ];

      win32u = wine-base.overrideAttrs (old: {
        name = "wine-win32u-${wineVersion}";
        patches = old.patches ++ win32uPatches;

        buildPhase = ''
          runHook preBuild
          cp ${wine-base}/lib/wine/x86_64-unix/ntdll.so dlls/ntdll/ntdll.so
          make -j$NIX_BUILD_CORES -o dlls/ntdll/ntdll.so dlls/win32u/win32u.so
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 dlls/win32u/win32u.so \
            $out/lib/wine/x86_64-unix/win32u.so
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for winex11.so, the X11 driver's unix half, the same way as
      # winewayland.so above.
      winex11Patches = [
        ./patches/winex11-foreign-window-offscreen.patch
      ];

      winex11 = wine-base.overrideAttrs (old: {
        name = "winex11-${wineVersion}";
        patches = old.patches ++ winex11Patches;

        buildPhase = ''
          runHook preBuild
          cp ${wine-base}/lib/wine/x86_64-unix/ntdll.so dlls/ntdll/ntdll.so
          cp ${wine-base}/lib/wine/x86_64-unix/win32u.so dlls/win32u/win32u.so
          make -j$NIX_BUILD_CORES \
            -o dlls/ntdll/ntdll.so -o dlls/win32u/win32u.so \
            dlls/winex11.drv/winex11.so
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 dlls/winex11.drv/winex11.so \
            $out/lib/wine/x86_64-unix/winex11.so
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for wineserver, a program of its own that links no other part of
      # Wine.
      serverPatches = [
        ./patches/server-completion-dead-waiter.patch
      ];

      wineserver = wine-base.overrideAttrs (old: {
        name = "wineserver-${wineVersion}";
        patches = old.patches ++ serverPatches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES server/wineserver
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 server/wineserver $out/bin/wineserver
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for ws2_32.dll, a PE module like dxgi.dll, in both its 64- and
      # 32-bit builds.
      ws2_32Patches = [
        ./patches/ws2_32-nla-network-list.patch
      ];

      ws2_32 = wine-base.overrideAttrs (old: {
        name = "wine-ws2_32-${wineVersion}";
        patches = old.patches ++ ws2_32Patches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES \
            dlls/ws2_32/x86_64-windows/ws2_32.dll \
            dlls/ws2_32/i386-windows/ws2_32.dll
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm644 dlls/ws2_32/x86_64-windows/ws2_32.dll \
            $out/lib/wine/x86_64-windows/ws2_32.dll
          install -Dm644 dlls/ws2_32/i386-windows/ws2_32.dll \
            $out/lib/wine/i386-windows/ws2_32.dll
          runHook postInstall
        '';

        postInstall = "";
      });

      # And for wined3d.dll, the same way as ws2_32.dll. The patch touches
      # only its PE side, so wined3d.so stays wine-base's own.
      wined3dPatches = [
        ./patches/wined3d-swapchain-no-rotate.patch
      ];

      wined3d = wine-base.overrideAttrs (old: {
        name = "wine-wined3d-${wineVersion}";
        patches = old.patches ++ wined3dPatches;

        buildPhase = ''
          runHook preBuild
          make -j$NIX_BUILD_CORES \
            dlls/wined3d/x86_64-windows/wined3d.dll \
            dlls/wined3d/i386-windows/wined3d.dll
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm644 dlls/wined3d/x86_64-windows/wined3d.dll \
            $out/lib/wine/x86_64-windows/wined3d.dll
          install -Dm644 dlls/wined3d/i386-windows/wined3d.dll \
            $out/lib/wine/i386-windows/wined3d.dll
          runHook postInstall
        '';

        postInstall = "";
      });

      # wine-base with winewayland.so, winex11.so, dxgi.dll, d3d11.dll,
      # win32u.so, wineserver, ws2_32.dll and wined3d.dll replaced by the
      # ones built above.
      #
      # A symlink tree rather than a copy, except where Wine works out its
      # own location: the loader from /proc/self/exe and ntdll.so from the
      # realpath of itself, which together decide the directory every
      # driver loads from. Left as symlinks they would resolve back into
      # wine-base, and Wine would load wine-base's own winewayland.so. That
      # covers both loaders, bin/.wine and lib/wine/x86_64-unix/wine, and
      # wine-preloader, which ntdll.so re-executes the process through, so
      # that /proc/self/exe is the preloader from then on.
      #
      # bin/wine is nixpkgs' compiled wrapper, with wine-base's store path
      # built into it (WINELOADER, and the loader it runs). Sharing
      # wine-base's derivation name keeps $out exactly as long as that path,
      # so swapping one for the other leaves the binary intact.
      wine-base-patched = pkgs.runCommand wine-base.name { } ''
        base=${wine-base}
        if [ "''${#out}" -ne "''${#base}" ]; then
          echo "store path lengths differ: $out vs $base" >&2
          exit 1
        fi

        cp -rs --no-preserve=mode "$base" "$out"

        # cp -rs points every link at wine-base's own entry, so links like
        # bin/regedit -> wine would land on wine-base's wrapper. Recreate
        # wine-base's relative links as they are, to stay inside $out.
        (cd "$base" && find . -type l) | while read -r link; do
          target=$(readlink "$base/$link")
          case "$target" in
            /*) ;;
            *) ln -sfn "$target" "$out/$link" ;;
          esac
        done

        for f in bin/.wine bin/wine lib/wine/x86_64-unix/wine \
                 lib/wine/x86_64-unix/wine-preloader lib/wine/x86_64-unix/ntdll.so; do
          rm "$out/$f"
          cp "$base/$f" "$out/$f"
          chmod u+w "$out/$f"
        done
        sed -i "s|$base|$out|g" "$out/bin/wine"
        if grep -q "$base" "$out/bin/wine"; then
          echo "bin/wine still names $base" >&2
          exit 1
        fi

        rm "$out/lib/wine/x86_64-unix/winewayland.so"
        cp ${winewayland}/lib/wine/x86_64-unix/winewayland.so \
          "$out/lib/wine/x86_64-unix/winewayland.so"

        rm "$out/lib/wine/x86_64-unix/winex11.so"
        cp ${winex11}/lib/wine/x86_64-unix/winex11.so \
          "$out/lib/wine/x86_64-unix/winex11.so"

        rm "$out/lib/wine/x86_64-windows/dxgi.dll"
        cp ${dxgi}/lib/wine/x86_64-windows/dxgi.dll \
          "$out/lib/wine/x86_64-windows/dxgi.dll"

        rm "$out/lib/wine/x86_64-unix/win32u.so"
        cp ${win32u}/lib/wine/x86_64-unix/win32u.so \
          "$out/lib/wine/x86_64-unix/win32u.so"

        rm "$out/lib/wine/x86_64-windows/d3d11.dll"
        cp ${d3d11}/lib/wine/x86_64-windows/d3d11.dll \
          "$out/lib/wine/x86_64-windows/d3d11.dll"

        rm "$out/bin/wineserver"
        cp ${wineserver}/bin/wineserver "$out/bin/wineserver"

        for arch in x86_64-windows i386-windows; do
          rm "$out/lib/wine/$arch/ws2_32.dll"
          cp ${ws2_32}/lib/wine/$arch/ws2_32.dll "$out/lib/wine/$arch/ws2_32.dll"

          rm "$out/lib/wine/$arch/wined3d.dll"
          cp ${wined3d}/lib/wine/$arch/wined3d.dll "$out/lib/wine/$arch/wined3d.dll"
        done
      '';

      # Runs one test file of a Wine test executable against a Wine build,
      # inside the Nix build sandbox: a new prefix, a display of its own and
      # Mesa's software renderer for OpenGL, so none of the machine's GPUs,
      # screens or sound devices is involved. The display is Xvfb for Wine's
      # X11 driver, or for its Wayland driver, which is what the virtualdj
      # command runs on, a headless weston or KWin with virtual outputs.
      # Only KWin has more than one output or a fractional scale: screens
      # gives their size, the same for all, and each output's scale and
      # position, set with kscreen-doctor as System Settings would.
      #
      # The heaps of both halves of Wine are checked. WINEDEBUG=warn+heap
      # makes the Windows side's heap check itself and fill freed memory
      # with 0xfeeefeee; glibc's malloc checks (libc_malloc_debug.so) do the
      # same for the Linux side, the drivers' heap, and abort the moment
      # they find it damaged. A read of freed memory often shows only in
      # what Wine logs, not in any result a test can check, so the check
      # fails on an err: line other than those in allowedErrors, as well as
      # on a failed or skipped test, a test that ran nothing, a crash, and a
      # test still running after timeout seconds.
      mkWineTest = { name, wine, exe, test, display ? "x11", env ? { },
                     screens ? { width = 1920; height = 1080; outputs = [ { scale = "1"; } ]; },
                     timeout ? 600, allowedErrors ? [ ] }:
        let
          inherit (pkgs) lib;
          kde = pkgs.kdePackages;
          wayland = display != "x11";
          # The driver logs the optional protocols a compositor lacks at
          # start: weston lacks all of them, KDE Plasma some, and KWin's
          # virtual outputs, drawn without a GPU, have no dmabuf.
          waylandErrors = [
            "err:waylanddrv:wayland_process_init Wayland compositor doesn't support"
          ];
          allowed = allowedErrors ++ lib.optionals wayland waylandErrors;
          testEnv = lib.concatStringsSep " "
            (lib.mapAttrsToList (n: v: "${n}=${lib.escapeShellArg (toString v)}") env);

          # KWin names its virtual outputs Virtual-0, Virtual-1, ...; the
          # first is the primary.
          outputNames = lib.imap0 (i: _: "Virtual-${toString i}") screens.outputs;
          doctorArgs = lib.concatStringsSep " " (lib.zipListsWith (n: o:
            "output.${n}.scale.${o.scale}"
            + lib.optionalString (o ? position) " output.${n}.position.${o.position}")
            outputNames screens.outputs);
          expectedScales = lib.concatStrings (lib.zipListsWith (n: o: "${n} ${o.scale}\n")
            outputNames screens.outputs);

          kwin = pkgs.writeShellScript "run-kwin" ''
            ${kde.kwin}/bin/kwin_wayland --virtual --no-lockscreen --no-global-shortcuts \
              --no-kactivities --socket wayland-test \
              --width ${toString screens.width} --height ${toString screens.height} \
              --output-count ${toString (lib.length screens.outputs)} > kwin.log 2>&1 &
            kwin=$!
            for i in $(seq 200); do
              [ -S $XDG_RUNTIME_DIR/wayland-test ] && break
              sleep 0.1
            done
            export WAYLAND_DISPLAY=wayland-test
            QT_QPA_PLATFORM=wayland ${kde.libkscreen}/bin/kscreen-doctor ${doctorArgs} \
              > kscreen.log 2>&1
            QT_QPA_PLATFORM=wayland ${kde.libkscreen}/bin/kscreen-doctor -o > outputs.log 2>&1
            ${run}
            kill $kwin || true
            wait $kwin || true
          '';

          run = pkgs.writeShellScript "run-wine-test" ''
            WINEDEBUG=-all ${wine}/bin/wineboot -i > wineboot.log 2>&1
            env ${testEnv} WINEDEBUG=warn+heap \
              LD_PRELOAD=${pkgs.glibc}/lib/libc_malloc_debug.so.0 \
              GLIBC_TUNABLES=glibc.malloc.check=3:glibc.malloc.perturb=165 \
              timeout ${toString timeout} ${wine}/bin/wine ${exe} ${test} > test.log 2>&1
            echo $? > status
            ${wine}/bin/wineserver -k
            exit 0
          '';
        in
        assert lib.elem display [ "x11" "weston" "kwin" ];
        assert display == "kwin" || lib.length screens.outputs == 1;
        pkgs.runCommand "wine-test-${name}" {
          nativeBuildInputs = {
            x11 = [ pkgs.xvfb-run ];
            weston = [ pkgs.weston ];
            kwin = [ pkgs.dbus ];
          }.${display};
        } ''
          export HOME=$TMPDIR WINEPREFIX=$TMPDIR/prefix
          # No Mono or Gecko installers: there is no network to fetch them.
          export WINEDLLOVERRIDES="mscoree,mshtml="
          # /run/opengl-driver is not in the sandbox; point libglvnd at Mesa.
          export LD_LIBRARY_PATH=${pkgs.mesa}/lib
          export __GLX_VENDOR_LIBRARY_NAME=mesa
          export __EGL_VENDOR_LIBRARY_FILENAMES=${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json
          export LIBGL_ALWAYS_SOFTWARE=1

          ${lib.optionalString wayland ''
            # The Wayland driver is chosen when there is no X display.
            unset DISPLAY
            export XDG_RUNTIME_DIR=$TMPDIR/xdg
            mkdir -m 700 $XDG_RUNTIME_DIR
          ''}
          ${{
            x11 = ''
              xvfb-run -a -s "-screen 0 ${toString screens.width}x${toString screens.height}x24" ${run}
            '';
            weston = ''
              weston --backend=headless --renderer=pixman --socket=wayland-test \
                --width=${toString screens.width} --height=${toString screens.height} \
                --idle-time=0 > weston.log 2>&1 &
              weston=$!
              for i in $(seq 100); do
                [ -S $XDG_RUNTIME_DIR/wayland-test ] && break
                sleep 0.1
              done
              WAYLAND_DISPLAY=wayland-test ${run}
              kill $weston || true
              wait $weston || true
            '';
            # KWin wants a session bus of its own.
            kwin = ''
              dbus-run-session --config-file=${pkgs.dbus}/share/dbus-1/session.conf -- ${kwin}
            '';
          }.${display}}

          # The test's own lines end in CRLF, Wine's debug lines in LF.
          tr -d '\r' < test.log > test.txt
          cat test.txt
          summary='.*:${test}:.* ([0-9]+) tests executed \(.*, ([0-9]+) failures?\), ([0-9]+) skipped\.'
          executed=$(sed -nE "s/$summary/\1/p" test.txt)
          failures=$(sed -nE "s/$summary/\2/p" test.txt)
          skipped=$(sed -nE "s/$summary/\3/p" test.txt)

          problems=""
          status=$(cat status)
          [ "$status" = 0 ] || problems="$problems exit status $status;"
          [ "$status" != 124 ] || problems="$problems still running after ${toString timeout} s;"
          [ -n "$executed" ] && [ "$executed" -gt 0 ] || problems="$problems no tests ran;"
          [ "''${failures:-1}" = 0 ] || problems="$problems ''${failures:-?} failures;"
          [ "''${skipped:-1}" = 0 ] || problems="$problems ''${skipped:-?} skipped;"
          grep -E '^[0-9a-f]+:err:' test.txt \
            ${lib.concatMapStrings (e: "| grep -vF -e ${lib.escapeShellArg e} ") allowed}> errors.txt || true
          [ ! -s errors.txt ] || problems="$problems $(wc -l < errors.txt) err: lines in the log;"
          ${lib.optionalString (display == "kwin") ''
            # Each output's scale, as KWin has it after kscreen-doctor.
            sed 's/\x1b\[[0-9;]*m//g' outputs.log \
              | awk '/^Output:/ { name = $3 } /^\tScale:/ { print name, $2 }' \
              | sort > scales.txt
            if ! printf '%s' ${lib.escapeShellArg expectedScales} | sort | cmp -s - scales.txt; then
              problems="$problems outputs not as asked;"
            fi
          ''}

          if [ -n "$problems" ]; then
            [ ! -s errors.txt ] || { echo "err: lines not allowed:"; cat errors.txt; }
            for log in weston kwin kscreen outputs; do
              [ ! -e $log.log ] || { echo "$log:"; tail -n 40 $log.log; }
            done
            echo "${name}:$problems" >&2
            exit 1
          fi
          cp test.txt $out
        '';

      # Built against wine-base's own winegcc/winebuild/widl, so bumping
      # wine-base above forces a pipeasio rebuild automatically.
      pipeasio = pkgs.stdenv.mkDerivation {
        # `name`, not `pname`+`version`: without a version to pair with
        # `pname`, mkDerivation exposes no `.name` attribute at all.
        name = "pipeasio";
        src = pipeasio-src;

        # wrapQtAppsHook: pipeasio-settings is a real Qt6 GUI app, so it
        # needs wrapping with the right plugin/QML search paths.
        # The mingw gcc links the driver's PE half (x86_64-windows/
        # pipeasio64.dll), the same cross compiler nixpkgs builds wine-base's
        # own PE modules with; the unixlib half uses the host gcc.
        nativeBuildInputs = with pkgs; [
          cmake ninja pkg-config wine-base qt6.wrapQtAppsHook
          pkgsCross.mingwW64.buildPackages.gcc
        ];
        # yaml-cpp, libarchive, zlib: the installation manager (pipeasio-manage),
        # which the settings panel builds on.
        buildInputs = with pkgs; [ pipewire qt6.qtbase yaml-cpp libarchive zlib ];

        # The driver log (PIPEASIO_DEBUG=1) names the commit it was built
        # from; the source here is no git checkout, so hand it over.
        cmakeFlags = [ "-DPIPEASIO_GIT_COMMIT=${pipeasio-src.rev}" ];
      };
    in
    {
      packages.${system} = {
        inherit wine-base winewayland winex11 dxgi d3d11 win32u wineserver ws2_32 wined3d wine-base-patched pipeasio
          dxgi-tests;

        # Patched Wine (wine-base-patched, which is wine-base with its
        # rebuilt winewayland.so) with PipeASIO merged into its own lib/wine
        # tree, with
        # every Wine entry point wrapped to put WINEDLLPATH on that tree.
        #
        # The wrapper is what makes PipeASIO loadable. nixpkgs' Wine wrapper
        # hard-codes WINELOADER to wine-base's own store path, and Wine derives
        # its builtin-DLL directory from that loader, so it searches
        # wine-base's lib/wine, which holds no PipeASIO. WINEDLLPATH is the one
        # DLL search path additive to the loader's own, so it is what brings
        # this joined tree into scope.
        #
        # Wrapping also leaves bin/wine a real file rather than a symlink into
        # wine-base, so pipeasio-register's `readlink -f "$(command -v wine)"`
        # probe for Wine's library directory lands in this tree too: it finds
        # the PipeASIO install with no PIPEASIO_PREFIX set.
        default = pkgs.symlinkJoin {
          name = "wine-vdj";
          paths = [ wine-base-patched pipeasio ];
          nativeBuildInputs = [ pkgs.makeWrapper ];
          postBuild = ''
            # Every entry point needs its own wrapper, not just `wine`. Wine
            # picks which program to run from argv[0] -- that is what makes
            # bin/{wineboot,regedit,winepath,...} work as symlinks to bin/wine
            # -- and a `#!` wrapper cannot forward argv[0]: the kernel drops it
            # and bash resets $0 to the wrapper's own path. Each wrapper
            # therefore targets the *same-named* path under wine-base-patched,
            # which is what keeps $0, and with it the program selection, intact.
            for path in ${wine-base-patched}/bin/*; do
              prog=$(basename "$path")
              target=$(readlink "$path" || echo "$prog")
              if [ "$prog" != wine ] && [ "$target" != wine ]; then continue; fi
              rm -f "$out/bin/$prog"
              makeWrapper "$path" "$out/bin/$prog" \
                --prefix WINEDLLPATH : "$out/lib/wine"
            done

            # pipeasio-register shells out to `wine` and `wineboot` by bare
            # name; put this tree's wrapped copies ahead of anything else on
            # PATH so it cannot register against some other Wine.
            rm -f "$out/bin/pipeasio-register"
            makeWrapper "${pipeasio}/bin/pipeasio-register" \
              "$out/bin/pipeasio-register" --prefix PATH : "$out/bin"
          '';
        };
      };

      # Tests of the call patterns VirtualDJ uses, run against the Wine that
      # VirtualDJ runs on. Build them through the top-level flake, so they
      # use the system's nixpkgs and the Wine already in the store:
      #   nix build path:/etc/nixos#checks.x86_64-linux.wine-vdj-dxgi
      checks.${system} = {
        dxgi = mkWineTest {
          name = "dxgi-vdj";
          wine = self.packages.${system}.default;
          exe = "${dxgi-tests}/bin/dxgi_test.exe";
          test = "vdj";
        };

        # VirtualDJ's load for two minutes, on the Wayland driver it runs on,
        # and on the X11 driver as a control: a failure on Wayland alone
        # points at the Wayland driver and its patches.
        stress-wayland = mkWineTest {
          name = "stress-wayland";
          wine = self.packages.${system}.default;
          exe = "${dxgi-tests}/bin/dxgi_test.exe";
          test = "vdj_stress";
          display = "weston";
          env.VDJ_STRESS_SECONDS = 120;
        };
        # The same on KWin, with the screens of a gig: the laptop's panel at
        # scale 1.45 and the TV to its right at scale 2, with the Visuals
        # window full screen on it. The TV is the panel's size, 2880x1800,
        # not its own 3840x2160: KWin's virtual outputs are all one size.
        stress-kwin = mkWineTest {
          name = "stress-kwin";
          wine = self.packages.${system}.default;
          exe = "${dxgi-tests}/bin/dxgi_test.exe";
          test = "vdj_stress";
          display = "kwin";
          screens = {
            width = 2880;
            height = 1800;
            outputs = [
              { scale = "1.45"; }
              { scale = "2"; position = "1987,0"; }
            ];
          };
          env.VDJ_STRESS_SECONDS = 120;
          env.VDJ_STRESS_MONITORS = 2;
        };
        stress-x11 = mkWineTest {
          name = "stress-x11";
          wine = self.packages.${system}.default;
          exe = "${dxgi-tests}/bin/dxgi_test.exe";
          test = "vdj_stress";
          env.VDJ_STRESS_SECONDS = 120;
        };

        # wineserver when a process in a job and the thread waiting on the
        # job's completion port die together. services.exe is that waiter
        # and winedevice.exe is in its job. With wineserver stopped, the job's
        # process is killed first and the waiter second, so wineserver handles
        # the first death while the waiter's client is already gone. Without
        # server-completion-dead-waiter.patch it then reads a freed object,
        # which glibc's checks turn into a crash every time.
        wineserver-job-kill = pkgs.runCommand "wine-test-wineserver-job-kill" {
          nativeBuildInputs = [ pkgs.procps ];
        } ''
          wine=${self.packages.${system}.default}
          export HOME=$TMPDIR WINEPREFIX=$TMPDIR/prefix
          export WINEDLLOVERRIDES="mscoree,mshtml=" WINEDEBUG=-all
          $wine/bin/wineboot -i > wineboot.log 2>&1
          $wine/bin/wineserver -k || true
          $wine/bin/wineserver -w

          export LD_PRELOAD=${pkgs.glibc}/lib/libc_malloc_debug.so.0
          export GLIBC_TUNABLES=glibc.malloc.check=3:glibc.malloc.perturb=165
          $wine/bin/wineserver -p60
          $wine/bin/wine cmd /c exit > start.log 2>&1
          for _ in $(seq 100); do
            pgrep -x winedevice.exe > /dev/null && break
            sleep 0.1
          done
          sleep 2
          server=$(pgrep -x wineserver)
          services=$(pgrep -x services.exe)
          devices=$(pgrep -x winedevice.exe)

          kill -STOP $server
          kill -KILL $devices
          sleep 0.3
          kill -KILL $services
          sleep 0.3
          kill -CONT $server
          sleep 3

          state=$(ps -o state= -p $server || true)
          case "$state" in
            ""|Z*)
              echo "wineserver died when a job's process and its waiter were killed" >&2
              exit 1
              ;;
          esac
          $wine/bin/wineserver -k || true
          echo "wineserver survived" > $out
        '';
      };
    };
}
