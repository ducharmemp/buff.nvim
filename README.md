# buff.nvim

Drive and inspect a separate Chromium or Chrome window from ordinary Neovim buffers. Chrome renders the page; buff exposes its tabs, accessibility tree, form controls, console, network events and JavaScript evaluation. Buff is independent of straps.nvim.

Targets Neovim 0.11 or newer and Chromium or Chrome. The full suite ran on Neovim 0.11.5 and 0.12.5 with Linux Chromium; macOS has not been exercised. Windows is not supported. Buff launches an isolated temporary browser profile with Chrome DevTools Protocol (CDP) pipe transport and does not expose a remote debugging port.

## Installation

Add this directory to Neovim's runtimepath, for example with lazy.nvim:

```lua
{ dir = "/path/to/buff", config = function()
  require("buff").setup()
end }
```

Set `chrome` or `BUFF_CHROME` to override browser discovery. Otherwise Buff checks `PATH` for `chromium`, `chromium-browser`, and `google-chrome`, in that order. If none is found on macOS, Buff asks Launch Services for registered Chromium and Google Chrome bundles, in that order. Use `:checkhealth buff` to see the selected executable.

`headless = true` makes both `:BuffStart` and `require("buff").start()` launch without a browser window; `:BuffStart!` also selects headless mode.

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

`plugins.buff.package` overrides the plugin package. Nixvim remains a consumer dependency; this flake does not depend on Nixvim. The plugin package does not include Chromium. `nix develop` provides Neovim, busted and nlua, plus Chromium on Linux. On Darwin, install Chromium or Google Chrome separately. If Home Manager exposes a trampoline that cannot launch the browser for Buff, or neither lookup finds the app, set `chrome` or `BUFF_CHROME` to the browser executable and confirm the path with `:checkhealth buff`.

## Start and use

1. Run `:BuffStart` to launch an isolated browser (headed by default); use `:BuffStart!` for headless Chrome. Run `:BuffTabs` to open `browser://tabs`.
2. In the tab buffer, type a URL on a new line, then `:write`. Bare domains, IP addresses and `localhost` default to HTTPS. Use an explicit scheme for other URLs. Edit a listed URL and write to navigate. Delete a row and write to close its tab; closing asks for confirmation. Title cards decorate URLs without becoming editable text. Press `<CR>` on a tab to inspect its page.
3. The page buffer shows flat accessibility rows. Edit the JSON value on a supported text, checkbox or native-select row, then `:write`. Press `<CR>` to activate a row, `gf` to follow a link, `gr` to refresh and `g?` to show keys.
4. Open `browser://<tab-id>/console` or `/network` for events. Open `/eval`, enter JavaScript and write to execute it. Results appear in a separate buffer. Run `:BuffStop` to stop the browser.

A `browser://` buffer is a control surface. Writing tabs or controls changes browser state; evaluating JavaScript can perform arbitrary page actions. Writes are sequential rather than atomic. A timeout after dispatch can leave an unknown outcome. Cached inspection remains available, but further queued operations require stopping and replacing the browser; a refresh cannot prove that delayed JavaScript stopped. Refreshing discards unsaved edits only after a confirmation. Browser logs may contain secrets; use `:write /path/to/file` from a log buffer to export to a new file (mode 0600). Existing paths are refused, including with `:write!`. `:wq` and `:wall` are not supported as browser-write completion signals because CDP actions finish after the Ex command returns.

In tabs, page, eval, console and network buffers, use `gp`, `ge`, `gc` and `gn` to switch to page, eval, console and network views. In tabs, `]]` and `[[` move between tab records; in page buffers, they move between actionable rows. Each view's winbar shows status and keys; `g?` opens view-specific floating help. Result buffers map only `g?`; use normal yank commands such as `yy`, `y{motion}` or visual `y` to copy text. Multiline results have initially open folds; `za` toggles a fold. Console and network events occupy one raw JSON line each, so folding does not collapse event details. Page rows remain flat. Network records preserve raw events and JSON form values.

Tab lifecycle notifications update titles and URLs when the tab buffer has no local edits. Navigation waits for a load-completion event before the controller queries tab metadata once. Later script-driven title changes depend on browser notifications or manual `gr`; Buff does not poll titles. Dirty buffers retain edits and show stale status instead of replacing text. Refresh asks before discarding edits. A stopped or disconnected browser requires a new session.

The first release supports ordinary controls in the main document. Select edits require an HTML option value, which may differ from the accessibility label shown in the buffer; inspect page options before writing. Custom widgets, password entry, cross-origin frames and physical trusted keyboard input are outside the form-edit contract. Automatic page subscriptions, CSS inspection, screenshots, persistent profiles, remote attachment, additional browsers and WebDriver BiDi are deferred.

## Operation API

`require('buff.api').version()` returns `1`. Create a client with `api.client({ interaction = 'noninteractive' })`. `client:submit(request, callback)` returns an operation with opaque `id` and `cancel_observation()`. Read retained records with `client:operation(id)` or attach a callback with `client:observe(id, callback)`, which returns an unsubscribe function. `client:release()` cancels queued work and removes that client's observers and subscriptions without stopping the browser. Cancelling observation after dispatch does not cancel the browser action.

Requests use `action` and an optional `target` containing opaque `browser`, `tab`, `document`, `node` or `view` identities returned by this API. Keep those Lua identities intact; callers providing JSON interfaces must map them to their own tokens. Supported actions are `start`, `stop`, `new_tab`, `navigate`, `close_tab`, `snapshot`, `evaluate`, `set_control`, `activate`, `follow`, `observe`, `unobserve`, `view`, `refresh_view`, `discard_view` and `export`. `evaluate` requires `source` and a strictly increasing integer `sequence` per client, including intentional repeats. `observe` requires `kind = 'console'` or `'network'`. `unobserve` takes `observation`. `view` opens a `kind` or accepts `command = 'help'`, `'next'` or `'previous'` with a view target. `export` takes `path` and either an observation or log-view target.

`client:inspect({ kind = ... })` reads cached `status`, `tabs`, `snapshot`, `views`, `events`, `operation` or `result` without starting the browser. Snapshot inspection uses a tab target; events use `observation`; operation and result use `operation`. A successful effect refreshes retained snapshots and tab metadata before reconciling open views. Dirty views retain edits and report stale status. Inspection does not request a fresh browser snapshot; submit `snapshot` for one.

Completion records expose `state`, `outcome`, `effect`, `completed_steps`, `error`, `value` and `reconciliation`. Inspect each view's stale, blocked and error fields rather than treating completion as proof that every buffer refreshed. An unknown outcome blocks subsequent queued dispatch until replacement. Noninteractive close and discard requests do not prompt; callers must obtain authorization before submission. Human buffer actions retain their confirmation prompts.

The scheduler bounds the queued backlog and completed-record count. Requests and retained outcome payloads have a 1 MiB estimated byte cap; completed payloads share an 8 MiB cap. Oversized outcomes omit payloads and report `retention = { truncated = true, bytes = ..., limit = ... }` while preserving execution outcome. Snapshot caches retain at most 256 captures under an 8 MiB aggregate cap. A capture above 1 MiB omits rows and reports `truncated`, `bytes` and `limit`. Byte estimates include string bytes and table/scalar overhead. Each API event observation retains at most 2000 events and 1 MiB of encoded event values; individual events above 256 KiB are dropped. A browser supports at most 128 API observations. Event inspection reports dropped counts and sequence revisions.

Cached snapshots always report `current = false` and `freshness = 'captured'` or `'stale'`. Controller operations and tab lifecycle notifications invalidate earlier captures. DOM-only external mutations cannot be detected without a new capture; inspection never claims the cached capture is current. Submit `snapshot` to capture again.

Human `require('buff').start()` and `stop()` calls share the scheduler and return operation handles when queued. Stop during startup preempts startup and blocks dispatch until physical cleanup completes. API stop requires a matching browser target except while starting; queued stops revalidate the lifecycle generation before dispatch. Admitted API stop has no ownership restriction or additional prompt. `client:generation()` and inspected `status.generation` return the cached monotonic generation. User `BuffLifecycle` events carry `{state, generation}` at starting/running/stopping/stopped transitions; start, stop, and unexpected active-backend disconnect increment generation. Disconnect invalidates cached resources and observations while retaining operation history and physical cleanup ownership. Cleanup errors preserve ownership and reject replacement; a later start retries cleanup and replaces only after success. Stopped inspection exposes no browser, tabs, or views. API records include their execution `resource_generation`; historical identities do not regain live validity. Late reconciliation and observation registration cannot publish obsolete resources, and late subscription cleanup runs once. Load the API before registering an adapter handler so obsolete subscriptions are disposed before the handler runs. Lifecycle events issue no browser requests.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the exact test commands and [DESIGN.md](DESIGN.md) for the buffer and transport contracts. `:help buff` contains the command reference.
