# Local LLM inference on the RTX 5060 Ti eGPU (modules/egpu.nix): llama.cpp
# built with CUDA, a `qwen-server` launcher for Qwen3-Coder-30B-A3B, the Pi
# coding agent connected to it, and the rea reverse-engineering tools for Pi.
#
# The NVIDIA driver only exists in the `egpu` specialisation, but this module
# is imported into the base system on purpose: a plain `nixos-rebuild switch`
# while booted into `egpu` activates the base profile, and anything scoped to
# the specialisation would drop off PATH.
#
# Model files are not managed by Nix. `qwen-server` downloads the GGUF on first
# run into ~/.cache/huggingface/hub (about 16.4 GB for IQ4_XS).
{ pkgs, username, ... }:

let
  # llama.cpp with the CUDA backend. nixpkgs' default CUDA capabilities include
  # 12.0 (Blackwell, RTX 50xx), and cache.nixos-cuda.org builds exactly this
  # derivation. Restricting cudaCapabilities to [ "12.0" ] would shrink the
  # package, but it would also change the hash and turn a download into a long
  # local CUDA compile.
  llama-cpp = pkgs.llama-cpp-cuda;

  port = 8080;

  # The router's model id, which Pi lists the model under.
  modelId = "qwen3-coder-30b";

  # Second preset: huihui-ai's abliterated Qwen3.8-27B, a dense model, so there
  # are no experts to move to RAM: the weights and a q8_0 KV cache have to fit
  # in the card's 16 GB. Projected by llama-fit-params with q8_0 KV (the card
  # has 15.4 GiB free):
  #   QWEN_DENSE_QUANT  QWEN_DENSE_CTX  VRAM
  #   IQ3_S (default)   98304           14.2 GiB
  #   IQ4_XS             32768           14.3 GiB
  #   IQ4_XS             65536           15.4 GiB (too tight)
  # IQ4_XS has better quality but leaves room for only about 32K. Pi assumes
  # 128K without --ctx-size, so the context stays pinned. The repo linked from
  # the model page holds only safetensors; the GGUFs are in its -GGUF sibling.
  # Sampling is Qwen3 thinking-mode defaults, not verified against this model's
  # generation_config.json.
  denseId = "qwen3.8-27b-abliterated";

  # Runs llama-server in router mode, which Pi's built-in llama.cpp provider
  # requires. The router starts a child llama-server for the model described in
  # the preset below, and reports the child's arguments in GET /models. Pi
  # reads --ctx-size from them as the model's context window, so the context is
  # pinned. Pi assumes 128K when it finds none.
  #
  # Qwen3-Coder-30B-A3B is a Mixture-of-Experts model with 48 layers, and nearly
  # all of its weights are experts. The KV cache grows with the context, and at
  # the full 256K it takes 13 GB of VRAM, so every layer's experts have to stay
  # in system RAM. A smaller context leaves room to move experts onto the GPU,
  # which should be faster. Projected by llama-fit-params for IQ4_XS, with q8_0
  # KV cache:
  #   QWEN_CTX  QWEN_CPU_MOE  VRAM      RAM
  #   262144    48 (default)  14.3 GiB  14.8 GiB
  #   131072    25            14.4 GiB   7.8 GiB
  #   65536     14            14.5 GiB   4.4 GiB
  #
  # fit = off, with the layers pinned: when VRAM is short, --fit answers with
  # -ngl 0, which would put the 13 GB KV cache in RAM next to the weights. This
  # host has 30 GB and no swap, so that would get the desktop OOM-killed. With
  # the placement pinned, loading fails instead.
  #
  # cache-ram = 0: llama-server would otherwise keep up to 8 GB of saved prompt
  # state in RAM, on top of the experts. The cost is reprocessing the prompt
  # after switching between Pi sessions.
  #
  # --models-max 1: the router also offers every other model in the Hugging
  # Face cache, and would load one next to this model. There's no memory for
  # two, so it has to unload this one first.
  #
  # The GGUF is unsloth's for its fixed tool-calling chat template. Sampling
  # defaults are from Qwen's generation_config.json. Extra arguments are passed
  # to the router, and command-line arguments override the preset.
  qwen-server = pkgs.writeShellApplication {
    name = "qwen-server";
    runtimeInputs = [ llama-cpp ];
    text = ''
      # Without the driver, the CUDA backend fails to load and llama.cpp
      # silently falls back to running a 30B model on the CPU. (A glob, not
      # compgen: writeShellApplication's bash is built without it.)
      gpus=(/proc/driver/nvidia/gpus/*)
      if [ ! -e "''${gpus[0]}" ]; then
        echo "qwen-server: no NVIDIA GPU. Boot the egpu specialisation and run 'sudo blackwell-egpu set 3'." >&2
        exit 1
      fi

      # Written at every start so QWEN_QUANT, QWEN_CTX and QWEN_CPU_MOE take
      # effect.
      preset="''${XDG_RUNTIME_DIR:-/tmp}/qwen-server.ini"
      settings() {
        cat <<SETTINGS
      ctx-size = ''${QWEN_CTX:-262144}
      parallel = 1
      fit = off
      n-gpu-layers = all
      n-cpu-moe = ''${QWEN_CPU_MOE:-48}
      cache-type-k = q8_0
      cache-type-v = q8_0
      cache-ram = 0
      temp = 0.7
      top-p = 0.8
      top-k = 20
      min-p = 0
      repeat-penalty = 1.05
      SETTINGS
      }
      {
        cat <<EOF
      version = 1

      [*]
      dedup-cache-models = true

      [${modelId}]
      load-on-startup = true
      hf-repo = unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF:''${QWEN_QUANT:-IQ4_XS}
      EOF
        settings
        cat <<EOF

      [${denseId}]
      hf-repo = huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF:UD-''${QWEN_DENSE_QUANT:-IQ3_S}
      ctx-size = ''${QWEN_DENSE_CTX:-98304}
      parallel = 1
      fit = off
      n-gpu-layers = all
      no-mmproj = true
      cache-type-k = q8_0
      cache-type-v = q8_0
      cache-ram = 0
      temp = 0.6
      top-p = 0.95
      top-k = 20
      min-p = 0
      EOF
      } > "$preset"

      exec llama-server --models-preset "$preset" --models-max 1 \
        --host 127.0.0.1 --port ${toString port} "$@"
    '';
  };

  # Prints the surroundings of each regex match in a minified file, where grep
  # would print the whole file as one line. Windows never overlap, so matches
  # close together cost no extra output. AFTER counts from the match's start.
  ctx = pkgs.writeShellApplication {
    name = "ctx";
    runtimeInputs = [ pkgs.coreutils pkgs.ripgrep ];
    text = ''
      usage="usage: ctx PATTERN FILE [BEFORE=200] [AFTER=400] [MAX=8]"
      if [ $# -lt 2 ] || [ $# -gt 5 ]; then
        echo "$usage" >&2
        exit 2
      fi
      pattern=$1 file=$2 before=''${3:-200} after=''${4:-400} max=''${5:-8}
      if ! [[ "$before$after$max" =~ ^[0-9]+$ ]] || [ ! -f "$file" ]; then
        echo "$usage" >&2
        exit 2
      fi

      # Not rg --replace: it reports wrong offsets after the first match.
      status=0
      matches=$(rg --no-config --text --only-matching --byte-offset \
        --no-filename --no-line-number -e "$pattern" -- "$file" | cut -d: -f1) || status=$?
      if [ "$status" -eq 1 ]; then
        echo "ctx: no matches" >&2
      fi
      if [ "$status" -ne 0 ]; then
        exit "$status"
      fi

      mapfile -t offsets <<< "$matches"
      echo "''${#offsets[@]} matches"

      shown=0 covered=0
      for offset in "''${offsets[@]}"; do
        [ "$offset" -lt "$covered" ] && continue
        if [ "$shown" -eq "$max" ]; then
          echo "[stopped at $max windows, rerun with a larger MAX]"
          break
        fi
        start=$(( offset > before ? offset - before : 0 ))
        start=$(( start > covered ? start : covered ))
        covered=$(( offset + after ))
        echo "--- @$offset ---"
        dd if="$file" iflag=skip_bytes,count_bytes bs=64K status=none \
          skip="$start" count="$(( covered - start ))" | tr '\000' ' '
        echo
        shown=$(( shown + 1 ))
      done
    '';
  };

  # On Pi's PATH so that the model doesn't lose turns on missing commands. As a
  # suffix, so anything already on the user's PATH wins.
  piTools = [ ctx pkgs.ripgrep pkgs.jq pkgs.python3 pkgs.unzip pkgs.asar ];

  # Pi (https://pi.dev): coding agent with a ~1.5k-token system prompt, which
  # leaves most of the local context window for code. Its built-in llama.cpp
  # provider is enabled by LLAMA_BASE_URL and picks up the model and its context
  # window from the router. Pi itself is updated through nixpkgs, so its pi.dev
  # version check is turned off. Under Wayland Pi copies and pastes (text and
  # images) by running wl-copy and wl-paste, so wl-clipboard is on its PATH too.
  pi = pkgs.symlinkJoin {
    name = "pi-coding-agent-${pkgs.pi-coding-agent.version}";
    paths = [ pkgs.pi-coding-agent ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/pi \
        --set-default LLAMA_BASE_URL http://127.0.0.1:${toString port} \
        --set-default PI_SKIP_VERSION_CHECK 1 \
        --suffix PATH : ${pkgs.lib.makeBinPath (piTools ++ [ pkgs.wl-clipboard ])}
    '';
    inherit (pkgs.pi-coding-agent) meta;
  };

  # rea (https://github.com/morluto/rea): reverse-engineering CLI and MCP
  # server, connected to Pi the way `rea setup --client pi` does it: an MCP
  # server entry in ~/.pi/agent/mcp.json plus rea's skill in ~/.agents/skills.
  #
  # `rea setup` itself would record the store path of rea's script, which
  # stops working once a rea update is garbage-collected, so the entry runs
  # the profile's `rea` instead.
  #
  # Pi's default `codemode` exposure keeps rea's ~250 tool definitions out of
  # the prompt. The model finds and calls them from codemode scripts.
  reaMcpServer = {
    type = "stdio";
    command = "/run/current-system/sw/bin/rea";
    args = [ "mcp" ];
  };

  # mcp-nixos (https://mcp-nixos.io/usage#option-5-pi-coding-agent): NixOS,
  # Home Manager and nixpkgs lookups. The docs run it with `uvx mcp-nixos`;
  # the nixpkgs package is the same server without the PyPI download at run
  # time. "lazy" starts it on first use.
  nixosMcpServer = {
    command = "/run/current-system/sw/bin/mcp-nixos";
    lifecycle = "lazy";
  };

  # Pi's default keepRecentTokens is 20000. In a 32K window (the dense 27B at
  # IQ4_XS) compaction then finds nothing to cut: it never starts, and the run
  # ends with "Response was truncated before completion" once the context runs
  # out mid-answer. Harmless at 96K. Keys are Pi's provider/modelId.
  piCompactionOverrides."llama.cpp/${denseId}".keepRecentTokens = 8000;

  # The model new Pi sessions start with. Only the router's first model
  # (qwen3-coder-30b) loads on startup, so Pi's first request loads this one,
  # replacing it (--models-max 1).
  piDefaults = {
    defaultProvider = "llama.cpp";
    defaultModel = denseId;
  };
in
{
  # Official NixOS CUDA binary cache. CUDA packages are unfree, so
  # cache.nixos.org doesn't carry them, and without this cache
  # llama-cpp would compile for 10 GPU architectures locally.
  nix.settings = {
    substituters = [ "https://cache.nixos-cuda.org" ];
    trusted-public-keys = [ "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=" ];
  };

  # llama-server (OpenAI-compatible API + web UI), llama-cli, llama-bench, ...
  environment.systemPackages = [ llama-cpp qwen-server pi pkgs.rea pkgs.mcp-nixos ];

  home-manager.users.${username} = { lib, ... }: {
    # Identical to the copy `rea setup` installs. Pi follows the symlink.
    home.file.".agents/skills/reverse-engineer-anything".source =
      "${pkgs.rea}/lib/node_modules/rea-agents/skills/reverse-engineer-anything";

    # Tool-use guidance for every Pi session, the tool output cap, and the
    # idle-suspend lock while Pi is working.
    home.file.".pi/agent/AGENTS.md".source = ./pi-agents.md;
    home.file.".pi/agent/extensions/output-cap.ts".source = ./pi-output-cap.ts;
    home.file.".pi/agent/extensions/sleep-inhibit.ts".source = ./pi-sleep-inhibit.ts;

    # Pi's config files stay plain files rather than links into the store,
    # because Pi writes to them (/mcp, `pi mcp add`, its own settings). So only
    # the keys below are set. Other servers and settings are kept, including
    # ones like `exposure` on rea's entry.
    home.activation.piConfig =
      let
        json = value: lib.escapeShellArg (builtins.toJSON value);
      in
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        # mergePiConfig FILE JSON_PATH JSON_OBJECT
        mergePiConfig() {
          local file="$HOME/.pi/agent/$1" tmp
          if [[ -v DRY_RUN ]]; then
            verboseEcho "Would update $file"
            return
          fi
          mkdir -p "$(dirname "$file")"
          tmp=$(mktemp "$file.XXXXXX")
          if { if [ -s "$file" ]; then cat "$file"; else echo '{}'; fi; } |
            ${pkgs.jq}/bin/jq --indent 2 --argjson path "$2" --argjson new "$3" \
              'setpath($path; (getpath($path) // {}) + $new)' > "$tmp"; then
            if cmp -s "$tmp" "$file"; then
              rm -f "$tmp"
            else
              if [ -e "$file" ]; then chmod --reference="$file" "$tmp"; fi
              mv "$tmp" "$file"
            fi
          else
            rm -f "$tmp"
            warnEcho "Not updating $file: it is not valid JSON."
          fi
        }

        mergePiConfig mcp.json ${json [ "mcpServers" "rea" ]} ${json reaMcpServer}

        mergePiConfig mcp.json ${json [ "mcpServers" "nixos" ]} ${json nixosMcpServer}

        mergePiConfig settings.json ${json [ "compaction" "modelOverrides" ]} ${json piCompactionOverrides}

        mergePiConfig settings.json ${json [ ]} ${json piDefaults}
      '';
  };
}
