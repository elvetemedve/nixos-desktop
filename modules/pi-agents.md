# Shell

This is NixOS. `rg`, `jq`, `python3`, `unzip`, `asar` and `ctx` are available. For any other missing command, run `nix run nixpkgs#<package> -- <args>` instead of switching language or using npx.

Search with shell one-liners, not Node or Python scripts:

- Count matches: `rg -oI 'a|b' FILE | sort | uniq -c`
- Minified or one-line files: `ctx PATTERN FILE [BEFORE=200] [AFTER=400] [MAX=8]` prints each regex match's 0-based byte offset and the bytes around it. Plain `grep` or `rg` would print the whole file.
- Byte range: `tail -c +START FILE | head -c LENGTH` (START is 1-based).
