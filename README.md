# tern-opencode-usage

Prompt-cache state for every native OpenCode pane, OpenCode Go windows,
and a local usage report — inside [Tern](https://docs.stencil.so/tern/guide/).

It is the Tern counterpart of two projects (see `NOTICE` for credits):
the Rune **Go usage+** plugin (`anak1n-twelf/opencode-rune-usage`) for
Go windows and the usage report, and **agent-cache-meter**
(`horizon-loop/agent-cache-meter`) for the cache meter shapes.

![OpenCode usage canvas: cache stats, Go windows, panes, and the usage report](docs/images/usage-canvas.png)

## What it shows

- **Status segment** (widget bar): `⛁ 4:12 · 97.6% hit` for the focused
  native pane; `⛁ cache cold` / `⛁ compacted` by stage. Click opens the canvas.
- **Tab titles**: a cache countdown suffix (`my-app ⛁ 4:12`, horizontal tabs).
- **Expiry toast**: one warning before a pane's prompt cache expires.
- **Canvas** (palette **OpenCode usage: open**):
  - OpenCode Go windows (5h / weekly / monthly) with pace and reset countdowns
  - Every native pane's cache: last-request split bar, hit %, prefix at
    stake, expiry, advice — **Focus** switches to a pane, **Compact** asks
    it to run `/compact`
  - Usage report for this computer: processed tokens, cache hit, per-model
    rows, and a sparkline, over 24h / 7d / 30d / 90d
- **Widget bar widget** `opencode-usage/go`: ring for the tighter of the
  5-hour and weekly Go windows, monthly in the text, hover card with all
  three windows and the focused pane's cache.

Inside a native chat, the companion (tern-opencode) itself draws a ⛁
chip beside the context meter and a floating `/usage` sheet; this
plugin covers the window-level view across panes.

## How it works

```text
opencode service (shared, local)
  ├─ tern-opencode companion ──► plugin-data/opencode-usage/panes/<pane>.json
  │                              (per-pane cache facts, deleted on exit)
  └─ this plugin's host half ──► tern.kv "limits" / "stats"
                                 (Go windows every 120 s, 30 s while the
                                  canvas is open; stats on request)
window half: reads both, derives stages, renders chrome + canvas
```

The host half authenticates with the running service's own record
(`~/.local/state/opencode/service.json`, url + password). It never
reads `auth.json` and never writes OpenCode config. Nothing leaves
the machine: no Console export in v1 (see `TODO.md` Phase 5).

## Install

Requires the [tern-opencode](https://github.com/linuxmobile/tern-opencode)
companion for per-pane cache facts (the Go/report surfaces work alone):

```sh
tern plugin link /path/to/tern-opencode-usage   # or: tern plugin install <git-url>
tern plugin reload
```

Then place the **OpenCode Go** widget from the palette (Edit widgets…).
The status segment appears in the widget bar's *Plugin segments* widget.

## Coexistence

- **tern-quotadeck** also shows OpenCode Go quota (multi-provider).
  Enable this plugin's Go widget *or* QuotaDeck's OC segment, not both.
- **agent-cache-meter** shows omp/Claude Code caches. Both plugins can
  be installed; this one only reads OpenCode pane files.

## Development

```sh
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau host.luau window.luau
tern plugin types .   # regenerates tern.d.luau after Tern upgrades (gitignored)
```

See `TODO.md` for the full implementation plan and open spikes.
