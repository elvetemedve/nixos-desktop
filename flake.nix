{
  description = "NixOS configuration";

  # the nixConfig here only affects the flake itself, not the system configuration!
  nixConfig = {
    # substituers will be appended to the default substituters when fetching packages
    extra-substituters = [
      "https://nix-community.cachix.org"
      "https://vicinae.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "vicinae.cachix.org-1:1kDrfienkGHPYbkpNj1mWTr7Fm1+zcenzgTizIcI3oc="
    ];
  };

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    vicinae = {
      url = "github:vicinaehq/vicinae";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    vicinae-extensions = {
      url = "github:vicinaehq/extensions";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    wine-vdj = {
      url = "path:./wine-vdj";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    blackwell-egpu-manager = {
      url = "github:DamianKA1993/blackwell-egpu-manager/v1.5.6";
      flake = false;
    };
    whisrs = {
      url = "github:y0sif/whisrs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ nixpkgs, home-manager, vicinae, vicinae-extensions, wine-vdj, ... }: {
    nixosConfigurations = {

      "ThinkPadP16s" = let
        username = "geza";
        specialArgs = { inherit username inputs; };
      in
        nixpkgs.lib.nixosSystem {
        modules = [
          ./hosts/ThinkPadP16s

          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.users.${username} = import ./users/${username}/home.nix;

            # Optionally, use home-manager.extraSpecialArgs to pass arguments to home.nix
            home-manager.extraSpecialArgs = inputs // specialArgs;
          }
        ];
        inherit specialArgs;
      };


      "ThinkPadX9-15" = let
        username = "geza";
        specialArgs = { inherit username inputs; };
      in
        nixpkgs.lib.nixosSystem {
        modules = [
          ./hosts/ThinkPadX9-15

          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.users.${username} = import ./users/${username}/home.nix;
            
            # Optionally, use home-manager.extraSpecialArgs to pass arguments to home.nix
            home-manager.extraSpecialArgs = inputs // specialArgs;
          }
        ];
        inherit specialArgs;
      };
    };

    # wine-vdj's tests, built here so they use this flake's nixpkgs and so
    # the Wine already in the store, not a Wine of their own.
    checks.x86_64-linux = {
      wine-vdj-dxgi = wine-vdj.checks.x86_64-linux.dxgi;
      wine-vdj-stress-wayland = wine-vdj.checks.x86_64-linux.stress-wayland;
      wine-vdj-stress-kwin = wine-vdj.checks.x86_64-linux.stress-kwin;
      wine-vdj-stress-x11 = wine-vdj.checks.x86_64-linux.stress-x11;
      wine-vdj-wineserver-job-kill = wine-vdj.checks.x86_64-linux.wineserver-job-kill;
    };

    # Logs VirtualDJ's memory and GPU buffers during a real session, reading
    # only /proc at idle priority. Start it before or after VirtualDJ.
    #   nix run path:/etc/nixos#vdj-memory-log -- [seconds between samples]
    packages.x86_64-linux.vdj-memory-log =
      nixpkgs.legacyPackages.x86_64-linux.writers.writePython3Bin
        "vdj-memory-log" { } (builtins.readFile ./modules/virtualdj/memory-log.py);

    # Times every VirtualDJ Visuals shader on this machine's GPU, off screen and
    # through VirtualDJ's Wine, and writes statistics to a folder in ~/Documents.
    # VirtualDJ must be closed. It changes nothing in VirtualDJ's files.
    #   nix run path:/etc/nixos#vdj-shader-bench -- [--size 1920x1080]
    packages.x86_64-linux.vdj-shader-bench = let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      mingw = pkgs.pkgsCross.mingwW64;
      exe = pkgs.runCommand "vdj-shader-bench-exe" {
        nativeBuildInputs = [ mingw.buildPackages.gcc ];
      } ''
        mkdir -p $out
        x86_64-w64-mingw32-gcc -O2 -Wall -static -L${mingw.windows.mcfgthreads}/lib \
          -o $out/vdj-shader-bench.exe ${./modules/virtualdj/shader-bench/bench.c} \
          -ld3d11 -luuid
      '';
      python = pkgs.python3.withPackages (ps: [ ps.pillow ]);
    in pkgs.writeShellApplication {
      name = "vdj-shader-bench";
      runtimeInputs = [
        wine-vdj.packages.x86_64-linux.default
        pkgs.coreutils pkgs.systemd
        pkgs.kdePackages.kde-cli-tools # kde-inhibit
      ];
      text = ''
        export VDJ_BENCH_EXE=${exe}/vdj-shader-bench.exe
        export VDJ_BENCH_GPU_REG=${./modules/virtualdj/gpu-pci-id.reg}
        exec ${python}/bin/python3 -I ${./modules/virtualdj/shader-bench/run.py} --size "''${VDJ_BENCH_SIZE:-1920x1080}" "$@"
      '';
    };

    # The same stress test (wine-vdj's vdj_stress.c) on this desktop: its
    # GPUs, KWin and screens, which the checks above cannot have, with Wine's
    # and glibc's heap checks and a guard that stops it before memory runs
    # out. It takes over the screens while it runs.
    #   nix run path:/etc/nixos#wine-vdj-stress -- [seconds, 1800 by default]
    packages.x86_64-linux.wine-vdj-stress = let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      wine = wine-vdj.packages.x86_64-linux.default;
      tests = wine-vdj.packages.x86_64-linux.dxgi-tests;
    in pkgs.writeShellApplication {
      name = "wine-vdj-stress";
      runtimeInputs = [
        wine pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.procps
        pkgs.kdePackages.kde-cli-tools # kde-inhibit
      ];
      text = ''
        seconds=''${1:-1800}
        # The TV must be on, unless asked otherwise.
        monitors=''${VDJ_STRESS_MONITORS:-2}
        log=$HOME/Documents/vdj-stress-$(date +%Y%m%d-%H%M%S).log

        if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
          echo "wine-vdj-stress: needs a Wayland session" >&2
          exit 1
        fi
        # As the virtualdj command runs: Wine's Wayland driver, and OpenGL
        # on the iGPU. A prefix of its own, so VirtualDJ's is not touched
        # and a VirtualDJ that is running keeps its own wineserver.
        unset DISPLAY
        export WINEPREFIX=''${XDG_CACHE_HOME:-$HOME/.cache}/wine-vdj-stress
        export WINEDLLOVERRIDES="mscoree,mshtml="
        mkdir -p "$WINEPREFIX" "$(dirname "$log")"
        [ -e "$WINEPREFIX/system.reg" ] || WINEDEBUG=-all wineboot -i
        # VirtualDJ's prefix settings that bear on drawing: DPI 192, and the
        # adapter DXGI reports.
        WINEDEBUG=-all wine regedit /S ${./modules/virtualdj/hidpi.reg}
        WINEDEBUG=-all wine regedit /S ${./modules/virtualdj/gpu-pci-id.reg}
        wineserver -k || true

        # The memory guard. A run once filled all 30 GB in ten minutes and the
        # kernel then killed KWin, so stop the test while the session still
        # has room, and record memory every two seconds to see what grew.
        min_mb=''${VDJ_STRESS_MIN_AVAILABLE_MB:-8192}
        memlog=''${log%.log}.memory.csv
        guard_tripped=$(mktemp)

        available_mb() { awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo; }
        shmem_of() {
          local pid
          pid=$(pgrep -o -x "$1" || true)
          [ -n "$pid" ] || { echo 0; return; }
          awk '/^RssShmem:/ { print int($2 / 1024) }' "/proc/$pid/status" 2>/dev/null || echo 0
        }
        guard() {
          # A failed sample must not end the guard.
          set +e
          local start=$SECONDS available shmem gpu pool
          echo "seconds,available_mb,shmem_mb,gpu_active_mb,gpu_pool_mb,test_shmem_mb,kwin_shmem_mb" > "$memlog"
          while :; do
            available=$(available_mb)
            shmem=$(awk '/^Shmem:/ { print int($2 / 1024) }' /proc/meminfo)
            gpu=$(awk '/^nr_gpu_active / { print int($2 * 4 / 1024) }' /proc/vmstat)
            pool=$(awk '/^nr_gpu_reclaim / { print int($2 * 4 / 1024) }' /proc/vmstat)
            echo "$((SECONDS - start)),$available,$shmem,''${gpu:-0},''${pool:-0},$(shmem_of dxgi_test.exe),$(shmem_of .kwin_wayland-w)" >> "$memlog"
            if [ "$available" -lt "$min_mb" ] && [ ! -s "$guard_tripped" ]; then
              echo "$available" > "$guard_tripped"
              echo "wine-vdj-stress: only $available MB available, stopping the test." >&2
              wineserver -k
              sleep 3
              pkill -KILL -x dxgi_test.exe
            fi
            sleep 2
          done
        }

        if [ "$(available_mb)" -lt "$min_mb" ]; then
          echo "wine-vdj-stress: only $(available_mb) MB available, wants $min_mb." >&2
          exit 1
        fi
        guard &
        guard_pid=$!
        trap 'kill "$guard_pid" 2>/dev/null || true; rm -f "$guard_tripped"' EXIT

        # Keep the screens on and unlocked. KWin holds a closed window's
        # buffers until its close animation ends, which needs rendering, so
        # with the screens off this test's windows pile up at about 5.7 GB a
        # minute. tail ends with this script, however it ends, and kde-inhibit
        # with it.
        kde-inhibit --power --screenSaver tail --pid=$$ -f /dev/null &

        echo "vdj_stress for $seconds s, log in $log. Alt+Tab here and Ctrl+C to stop early."
        echo "Stops by itself if available memory falls below $min_mb MB; memory log in $memlog."
        set +e
        # glibc's strictest settings that work with NVIDIA's driver loaded.
        # Under its debug library, which the sandbox checks use, NVIDIA's EGL
        # aborts in a realloc at start with no heap damage. Without a
        # per-thread cache or fast bins every free goes through the checks
        # that reported VirtualDJ's crash, and freed memory is poisoned.
        VDJ_STRESS_SECONDS=$seconds VDJ_STRESS_MONITORS=$monitors WINEDEBUG=warn+heap \
          GLIBC_TUNABLES=glibc.malloc.tcache_count=0:glibc.malloc.mxfast=0:glibc.malloc.perturb=165 \
          timeout $((seconds + 300)) wine ${tests}/bin/dxgi_test.exe vdj_stress 2>&1 | tee "$log"
        status=''${PIPESTATUS[0]}
        set -e
        wineserver -k || true

        # Keep recording for a while: what the compositor gives back once the
        # test is gone is half of what the memory log is for.
        sleep 20
        kill "$guard_pid" 2>/dev/null || true

        summary=$(tr -d '\r' < "$log" | grep -E ':vdj_stress: [0-9]+ tests executed' || true)
        errors=$(tr -d '\r' < "$log" | grep -E '^[0-9a-f]+:err:' \
          | grep -vF "Wayland compositor doesn't support" || true)
        echo
        echo "''${summary:-No summary line: the test did not finish.}"
        if [ "$status" = 124 ]; then
          echo "Still running $((seconds + 300)) s after it started: a hang."
        elif [ "$status" != 0 ]; then
          echo "Exit status $status."
        fi
        if [ -n "$errors" ]; then
          echo "err: lines:"
          echo "$errors"
        fi
        if [ -s "$guard_tripped" ]; then
          echo "Stopped by the memory guard at $(cat "$guard_tripped") MB available."
        fi
        echo "Available memory now: $(available_mb) MB."
        if [ "$(available_mb)" -lt "$min_mb" ]; then
          echo "That is still low: save your work and log out, so KWin lets go of the buffers."
        fi
        echo "Log: $log"
        echo "Memory: $memlog"
        [ ! -s "$guard_tripped" ] && [ "$status" = 0 ] && [ -z "$errors" ] && [ -n "$summary" ] \
          && ! grep -qE ', [1-9][0-9]* failures?\)' <<< "$summary"
      '';
    };
  };
}
