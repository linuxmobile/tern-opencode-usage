# tern-opencode-usage — implementation TODO

A Tern plugin showing OpenCode Go quota, prompt-cache state, and usage
history — the Tern counterpart of two existing projects, credited in
`NOTICE`:

- `anak1n-twelf/opencode-rune-usage` ("Go usage+") — the Rune plugin
  whose surfaces this mirrors: session-header chips (Go ring, session
  stats), the Settings usage report (Cost/Tokens/Limits, 24h–90d,
  This computer / Console), and the `Ctrl+Alt+U` side panel. Its model
  code (`limits.js`, `model.js`, `reportmodel.js`, `sessionstats.js`)
  is the reference for the arithmetic ported here.
- `horizon-loop/agent-cache-meter` — prompt-cache meter for omp and
  Claude Code, with a Tern plugin. Its shapes are the reference for
  the cache side: last-request read/write/uncached split, stage
  badges (warm / expiring / cold / reset by /compact), expiry
  countdown, per-pane state files, an all-agents canvas, and the
  status-segment / tab-title / expiry-toast chrome.

## Architecture (three planes, one direction of data flow)

```text
opencode service (shared, /api, basic auth from service.json)
  │
  ├─ companion (tern-opencode Go program, per pane)
  │    knows the exact session: per-step tokens (SSE step.ended,
  │    snapshot messages, session record), compaction stamps,
  │    catalog list prices
  │    └─ publishes facts ──► plugin-data/opencode-usage/panes/<pane>.json
  │         (atomic write, deleted on exit; schema "v": 1 below)
  │
  ├─ host half of THIS plugin (one per machine)
  │    polls only what needs no session: Go windows
  │    (/api/experimental/usage/limits) and range stats
  │    (/api/experimental/session/stats?from&to&tools)
  │    └─ publishes ──► tern.kv: "limits", "stats"
  │
  └─ window half of THIS plugin (per window)
       reads pane files + kv; derives stages; renders chrome:
       status segment, tab titles, widget bar widget, canvas,
       settings canvas, expiry toast (1 s tick)
```

Rules that follow from the planes:

- The companion never polls limits/stats. Go quota in the companion
  would duplicate `tern-quotadeck` (tern-opencode D6) and multiply
  polls per pane.
- This plugin never reads `auth.json`. Service access uses the same
  record the companion trusts: `$XDG_STATE_HOME/opencode/service.json`
  (fallback `~/.local/state/opencode/service.json`), `url` +
  `password`, user `opencode` (or `$OPENCODE_SERVER_USERNAME`).
- Stage derivation (`warm/expiring/cold/compacted`, advice, countdown
  text) lives in the window half, from raw facts — the same split
  agent-cache-meter uses (its Tern plugin recomputes `stage()` from
  `expiresAt`).
- One host poller per machine, never per window or pane.

## Contracts

### Pane state file (companion → this plugin), `v: 1`

One JSON per pane at `<Tern config>/plugin-data/opencode-usage/panes/<TERN_PANE>.json`,
written atomically (tmp + rename) on change, deleted on exit.

| Field | Meaning |
| --- | --- |
| `v`, `pane`, `session`, `label`, `model` | identity; `label` = session title or cwd base |
| `stage` | publisher's stage at publish time (consumers recompute) |
| `coldAdvice` | `"compact"` when cold, else `""` (agent-cache-meter pattern) |
| `last` | last request: `read`, `write`, `uncached` (= input), `total`, `hitPct`, `at` (epoch ms) |
| `totals` | same shape, session-cumulative |
| `prefixTokens` | tokens at stake: context used, else last prompt size |
| `ttlMs`, `expiresAt` | 0 when no TTL is known — consumers must not invent a countdown |
| `rewriteCost`, `saved`, `priced` | list-price estimates (current model); absent when unpriced |
| `compactedAt` | epoch ms of the last compaction, 0/absent when never |
| `history[]` | last 8 requests, oldest first, same shape as `last` |
| `updatedAt` | epoch ms |

### kv keys (host ↔ window, this plugin only)

| Key | Written by | Shape |
| --- | --- | --- |
| `settings` | window | settings table (below) |
| `limits` | host | `{windows={rolling\|weekly\|monthly={used=%, resets_at=ms, limited=bool}}, updated=epoch_s, error=?}` |
| `limits_request` | window | epoch s of last fast-path request (canvas open) |
| `stats` | host | `{gen, whole=<data>, buckets={<data>\|false,...}, updated=epoch_s}` |
| `stats_request` | window | `{from=ms, to=ms, buckets={{from=,to=},...}, gen}` |

### Settings (window canvas, plugin kv)

- `segment.show`, `segment.format` (`countdown+hit` | `countdown`),
  `segment.clickOpensCanvas`
- `tabs.suffix`, `tabs.when` (`always` | `near-expiry`)
- `toast.show`, `toast.leadSeconds` (60), `toast.skipFocused`, `toast.skipWarmed`
- `canvas.scope` (`all-sessions` | `this-session`), `canvas.open`
  (`beside` | `tab`), `canvas.refreshSeconds` (1)
- `go.mode` (`remaining` | `used`) — which number the widget reads
  (Rune's display option; default `remaining`, like QuotaDeck)

## Phase 0 — spikes (verify against the live service before trusting)

- [x] Probe `GET /api/experimental/usage/limits` with the service
      password — verified live 2026-12-17: `data.go.{rolling,weekly,monthly}`
      `{percent, resetsAt(ms), limited}` exactly as Rune's `model.js`
      reads them. (The host half's first poll wrote this to kv.)
- [x] Probe `GET /api/experimental/session/stats?from&to&tools=detail|none`
      — verified live 2026-12-17: `data.models[]` rows
      (`model{providerID,id,variant}`, `tokens{input,output,reasoning,
      cache{read,write}}`, `steps`, `cost`), plus totals (`tokens`,
      `cost`, `sessions`, `prompts`, `steps`, `activity[{date,steps}]`).
      `tools=detail` adds `data.tools{totals{calls,succeeded,failed,
      unfinished}, usage[{name,calls,succeeded,failed,durationP50}]}`;
      `tools=none` returns `{mode:"none"}`.
- [x] Probe `GET /api/model` cost tiers — verified live 2026-12-17:
      nested `cache:{read,write}` (flat fields absent); first tier is
      the base tier, later tiers carry a `tier` object. No cache-TTL
      fields anywhere in the model record (`capabilities` has only
      tools/input/output/temperature) — the companion's
      anthropic/claude + env heuristic stands.
- [ ] Confirm the pane env the companion sees (`TERN_PANE` numeric id?)
      and that `cx.agents:list()` pane ids match state-file names.
      (Companion publishes under its sanitized pane key either way;
      the window half matches by string, live-pane filtered.)
- [ ] Confirm `cx.canvas:open/get/set`, `tern.ui.table`, `ui.spark`,
      and `ui.meter_parts_cell` render on current Tern (agent-cache-meter
      was written against 0.9.13; this repo targets current).
- [x] Chart truth — resolved from the Elements docs (motion.md):
      `chart` kind `area`/`line` takes several series natively
      (`{label, token?, values}`), so Rune's per-provider area chart
      is parity-complete; no SVG needed.

## Phase 1 — companion cache meter (tern-opencode, D75) ✅ done

Done in tern-opencode (`feat: prompt-cache meter and floating usage
sheet`): per-step/session token accounting (snapshot sum, SSE
`session.step.ended`, session-record seed, ACP turn usage), ⛁ chip by
the context meter, `/usage` + `/context` as a floating `ui.Overlay`
sheet (stage, split meter, session hit + list-price savings, last-8
requests, session block), compaction stamps, 1 s tick while the sheet
is open, and pane state-file publishing per the contract above.

- [ ] Live check in a real pane: chip stages, countdown, sheet values
      against `opencode stats`; idle-going-cold transition.
- [ ] Double-count audit: snapshot rebuild (resets + sums) vs a
      `step.ended` landing for a step already in the snapshot; reload /
      merge-append paths; child sessions must not pollute totals.
- [ ] ACP fallback semantics: prompt-result usage is turn-aggregated —
      confirm before trusting its `last` split; label in sheet if not.
- [ ] Compaction step counting: the summary step lands in session
      totals via the session record but must not become `last`.

## Phase 2 — window chrome (this plugin, `window.luau`) ✅ v1

Ported from agent-cache-meter's Tern plugin, adapted to the contract:

- [x] Load pane files (live panes only, `v == 1`), `stage()` derivation
      (compacted / cold / expiring / warm; `unknown` when `ttlMs == 0`)
- [x] Status segment `⛁ 4:12 · 97.6% hit` / `⛁ cache cold` /
      `⛁ compacted`, tone by stage, click opens the canvas
- [x] Tab-title countdown suffix (horizontal tabs; user-renamed tabs
      keep their name, per the Chrome docs' formatter guidance)
- [x] Expiry toast once per pane+expiry, skip-focused option
- [x] Canvas: all-panes table (split bar, hit %, prefix, expiry meter,
      warming n/a, advice), Focus + Compact actions, KPIs, focused-pane
      hit-rate sparkline
- [x] Settings canvas (toggles/enums/number prompt), saved to kv
- [x] 1 s tick chain with revive-on-event (focus/agent_state/window_start);
      chrome refresh gated to countdown-active or signature change
      (Chrome docs: refresh from a timer only while something counts)

Remaining:

- [ ] `canvas.scope = this-session` narrowing (needs session→tab map;
      agent-cache-meter has it — port when the canvas earns a scope toggle)
- [ ] Verify toast/segment/tab behaviour live in Tern; tune tick cost
      (full state reload each second — cache if panes grow)

## Phase 3 — host poller (this plugin, `host.luau`) ✅ v1

- [x] Service discovery (state-dir record, basic auth via
      `tern.base64.encode`), `tern.fetch` GETs, 15 s timeout
- [x] Limits: unconditional 120 s slow poll + 30 s fast path when the
      canvas bumps `limits_request`; last good reading kept on error
- [x] Stats: on `stats_request`, fetch whole range (`tools=detail` —
      v1 fetches it but the canvas does not read tool detail yet) plus
      each bucket (`tools=none`), publish when all settle; stale `gen`
      drops results
- [ ] Retry/backoff when service is down (currently: next tick);
      never log the password; surface `error` in the canvas

## Phase 4 — Go windows widget + model (Rune parity) 🔶 partial

Ported arithmetic (from Rune `model.js`): window start (5 h / 7 d /
calendar month UTC), `viewWindow` pace (ahead/even/under/idle/limited),
projected run-out, `tightest` of rolling+weekly, monthly separately.

- [x] Widget `go` (host half, per the Chrome docs' host-widget
      pattern — its data lives on the host): ring = tightest used
      fraction, text = monthly used/remaining per `go.mode`; hover
      card rows = 3 windows with pace + reset countdown
- [x] Canvas Go card: three window rows (used %, bar, pace, reset in)
- [ ] `go.mode` setting row in the settings canvas
- [ ] Widget graph style: series of tightest-used samples (host keeps
      a bounded history in kv, like QuotaDeck's remaining history)
- [ ] Coexistence note: enabling this widget and QuotaDeck's OC
      segment shows Go twice — document "pick one" in README

## Phase 5 — usage report canvas (Rune Settings parity) 🔶 partial

Whole-range stats → totals (port of Rune `reportmodel.totals`):
processed, cached/uncached input, output, reasoning, cache write,
list-price value, cache savings (`read × (input − cacheRead)`),
session hit rate. Per-bucket series → provider series (top 3 +
other, `opencode-go` folded into `opencode`), model rows.

- [x] Canvas report section: hero numbers (processed tokens, list
      value, cache savings, hit %), per-provider totals table,
      per-model rows (tokens, steps, value)
- [x] Ranges 24h / 7d / 30d / 90d as canvas actions (re-request stats)
- [ ] Measure switch Cost / Tokens / Limits (Limits = Go windows with
      pace over the range — needs per-bucket limits, which the limits
      endpoint does not history-serve; decide: current windows only)
- [x] Chart: multi-series `area` chart of per-bucket processed tokens
      by provider (top 3 + other, `opencode-go` folded to `opencode`),
      bucket-date labels from the host's published bucket starts
- [x] Tool detail (`tools=detail`): totals line + top-8 tools by calls
      (calls, success %, p50 ms) under the model table
- [ ] This-computer only. Console (`opencode.ai` export + stored key)
      is a separate, opt-in phase: key storage on Linux would be
      plaintext plugin kv (QuotaDeck precedent) — needs an explicit
      security decision first; DPAPI-style protection does not exist here

## Phase 6 — companion completions (tern-opencode follow-ups)

- [ ] TTL from catalog — Phase 0 found no TTL field; revisit on upstream change. Publish
      `ttlMs` from it and drop the anthropic/env heuristic to fallback
- [ ] `coldAdvice` payback model (agent-cache-meter): recommend
      /compact only when the summary+rewrite pays back within N turns;
      needs OpenCode compaction cost inputs (summary request usage is
      in session tokens — probe what the server exposes)
- [ ] `/usage` sheet: rewrite-cost uses prefix × write price for the
      whole prefix; refine with a shared-head estimate (first request's
      read size stays cached across sessions, per agent-cache-meter)
- [ ] `/usage` sheet: turns/steps/TPS/TTFT (port Rune
      `sessionstats.js` derive + burst-window TPS); requires
      `firstToken`/`streamed` on `Message.Time` in tern-opencode
- [ ] Meter `show` modes (`always` | `near-expiry` | `off`) — companion
      has no settings UI today; env (`TOPENCODE_CACHE_METER=off`) first

## Phase 7 — release

- [ ] `luau-lsp analyze` clean against current `tern.d.luau`
      (`tern plugin types .` regenerates; the file stays gitignored)
- [ ] `tern plugin link .` + live check: segment, widget placement,
      canvas open/focus/compact, settings persistence, toast
- [ ] Screenshots for README (canvas warm/cold, widget ring+card)
- [ ] README: install, coexistence with QuotaDeck and with
      agent-cache-meter (both may be installed; this plugin only
      reads `opencode`-family state files), privacy (local service
      only; nothing leaves the machine in v1)
- [ ] Version bump + tag; record the tern-opencode companion commit
      this plugin's `v: 1` schema was written against
