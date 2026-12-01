# Development

Requires Neovim 0.11+, Chromium or Chrome, and Nix. `nix develop` provides Neovim, busted and nlua on x86_64-linux, aarch64-linux and aarch64-darwin, plus Chromium on Linux. Intel Macs are not supported. On Darwin, install Chromium or Google Chrome separately. Buff checks registered app bundles if PATH lookup fails; set `BUFF_CHROME` to override discovery. The full suite ran on Neovim 0.11.5 and 0.12.5 with Linux Chromium. macOS runtime behavior remains unverified.

Check the flake and build the plugin:

```sh
nix flake check path:. --no-write-lock-file
nix build path:.#default --no-link --no-write-lock-file
```

`checks.<system>.unit-tests` runs each spec in a fresh process with isolated HOME and XDG directories. It excludes `tests/chromium_spec.lua` explicitly. The development-shell suite below requires the real browser and retains Chromium's sandbox.

Run one spec through busted and nlua:

```sh
nix shell nixpkgs#luajitPackages.busted nixpkgs#luajitPackages.nlua --command busted tests/buffers_spec.lua
```

The real browser spec uses the same browser discovery as startup. Set `BUFF_CHROME` to test a specific executable:

```sh
BUFF_REQUIRE_CHROME=1 nix shell nixpkgs#luajitPackages.busted nixpkgs#luajitPackages.nlua --command busted tests/chromium_spec.lua
```

Run each spec in a fresh Neovim for the full suite:

```sh
nix develop path:. --no-write-lock-file --command bash -c 'fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
```

To test the Neovim 0.11.5 baseline, run the same suite with that Neovim ahead of the nlua runner on PATH:

```sh
nix shell 'github:NixOS/nixpkgs/nixos-25.05#neovim' nixpkgs#luajitPackages.busted nixpkgs#luajitPackages.nlua --command bash -lc 'export PATH=$(nix eval --raw "github:NixOS/nixpkgs/nixos-25.05#neovim.outPath")/bin:$PATH; fail=0; for spec in tests/*_spec.lua; do BUFF_REQUIRE_CHROME=1 busted "$spec" || fail=1; done; exit "$fail"'
```

Load the plugin and check help tags:

```sh
nvim --headless -u NONE --cmd 'set rtp+=.' -c 'runtime plugin/buff.lua' -c 'lua require("buff").setup()' -c 'helptags doc' -c 'qa!'
```

Tests must assert observable browser effects. For each new assertion, invert its condition and verify failure, then restore it. Do not run the specs together in one busted process; they share Neovim process state. Do not create commits or other version-control artifacts.
