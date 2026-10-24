# buff.nvim

Drive and inspect a separate Chromium or Chrome window from ordinary Neovim buffers. Chrome renders the page; buff exposes its tabs, accessibility tree, form controls, console, network events and JavaScript evaluation. Buff is independent of straps.nvim.

Targets Neovim 0.11 or newer and Chromium or Chrome. The full suite ran on Neovim 0.11.5 and 0.12.5 with Linux Chromium; macOS has not been exercised. Windows is not supported. Buff launches an isolated temporary browser profile with Chrome DevTools Protocol (CDP) pipe transport and does not expose a remote debugging port.

## Installation

Add this directory to Neovim's runtimepath, for example with lazy.nvim:

```lua
{ dir = "/path/to/buff", config = function()
  require("buff").setup({ chrome = "/path/to/chromium" })
end }
```

`chrome` defaults to the detected Chromium executable. `headless = true` makes both `:BuffStart` and `require("buff").start()` launch without a browser window; `:BuffStart!` also selects headless mode. Use `:checkhealth buff` to inspect the local installation.

### Nix

The flake exports `packages.<system>.buff-nvim` (also `default`), `overlays.default`, and `nixvimModules.buff` (also `default`) for Linux on x86_64 and aarch64, and Darwin on aarch64. Intel Macs are not supported. Add the package to Neovim's plugin list, or use the overlay's `pkgs.vimPlugins.buff-nvim`.

For Nixvim, add buff as a flake input and import its module:

```nix
{
  imports = [ inputs.buff.nixvimModules.buff ];
  plugins.buff = {
    enable = true;
    settings = { headless = true; timeout = 10000; };
  };
}
```

`plugins.buff.package` overrides the plugin package. Nixvim remains a consumer dependency; this flake does not depend on Nixvim. The plugin package does not include Chromium. `nix develop` provides Neovim, busted and nlua, plus Chromium on Linux. On Darwin, install Chrome separately and set `chrome` or `BUFF_CHROME` to its executable path.

## Start and use

1. Run `:BuffStart` to launch an isolated browser (headed by default); use `:BuffStart!` for headless Chrome. Run `:BuffTabs` to open `browser://tabs`.
2. In the tab buffer, type a URL on a new line, then `:write`. Bare domains, IP addresses and `localhost` default to HTTPS. Use an explicit scheme for other URLs. Edit a listed URL and write to navigate. Delete a row and write to close its tab; closing asks for confirmation. Title cards decorate URLs without becoming editable text. Press `<CR>` on a tab to inspect its page.
3. The page buffer shows flat accessibility rows. Edit the JSON value on a supported text, checkbox or native-select row, then `:write`. Press `<CR>` to activate a row, `gf` to follow a link, `gr` to refresh and `g?` to show keys.
4. Open `browser://<tab-id>/console` or `/network` for events. Open `/eval`, enter JavaScript and write to execute it. Results appear in a separate buffer. Run `:BuffStop` to stop the browser.

A `browser://` buffer is a control surface. Writing tabs or controls changes browser state; evaluating JavaScript can perform arbitrary page actions. Writes are sequential rather than atomic. A timeout after an action is dispatched can leave its outcome unknown; inspect the browser before submitting a new action. Refreshing discards unsaved edits only after a confirmation. Browser logs may contain secrets; use `:write /path/to/file` from a log buffer to export to a new file (mode 0600). Existing paths are refused, including with `:write!`. `:wq` and `:wall` are not supported as browser-write completion signals because CDP actions finish after the Ex command returns.

In tabs, page, eval, console and network buffers, use `gp`, `ge`, `gc` and `gn` to switch to page, eval, console and network views. In tabs, `]]` and `[[` move between tab records; in page buffers, they move between actionable rows. Each view's winbar shows status and keys; `g?` opens view-specific floating help. Result buffers map only `g?`; use normal yank commands such as `yy`, `y{motion}` or visual `y` to copy text. Multiline results have initially open folds; `za` toggles a fold. Console and network events occupy one raw JSON line each, so folding does not collapse event details. Page rows remain flat. Network records preserve raw events and JSON form values.

Tab lifecycle notifications update titles and URLs when the tab buffer has no local edits. Navigation waits for a load-completion event before the controller queries tab metadata once. Later script-driven title changes depend on browser notifications or manual `gr`; Buff does not poll titles. Dirty buffers retain edits and show stale status instead of replacing text. Refresh asks before discarding edits. A stopped or disconnected browser requires a new session.

The first release supports ordinary controls in the main document. Select edits require an HTML option value, which may differ from the accessibility label shown in the buffer; inspect page options before writing. Custom widgets, password entry, cross-origin frames and physical trusted keyboard input are outside the form-edit contract. Automatic page subscriptions, CSS inspection, screenshots, persistent profiles, remote attachment, additional browsers and WebDriver BiDi are deferred.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the exact test commands and [DESIGN.md](DESIGN.md) for the buffer and transport contracts. `:help buff` contains the command reference.
