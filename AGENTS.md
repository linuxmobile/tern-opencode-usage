# tern-opencode-usage

Tern plugin for OpenCode prompt-cache state, Go windows, and local
usage reporting. Companion: `../tern-opencode` (Go, publishes per-pane
state files, schema `v: 1` — see `TODO.md` contracts). Read `TODO.md`
before designing anything.

## Hard rules

### Comments

- Narrative comments are banned: no prose narrating what code does,
  its history, or inline design argument. File-header doc comments
  and short signature docs only. Put the why in `TODO.md` instead.

### Commits

- Subject: conventional and short (`feat:`, `fix:`, `docs:`, `chore:`).
- Body: bullets only, max 5, each one short line.
- One entire feature is one commit; amend unpushed iterations.
- Never leave a finished feature uncommitted.

## Invariants

- For Tern APIs, check the documentation at
  <https://docs.stencil.so/tern/> (every page has a `.md` form)
  alongside the generated `tern.d.luau` — never the SDK alone: docs
  are normative for behaviour (formatter budgets, refresh rules,
  which half may do what), the types only for shapes.
- Never read `auth.json`; never write OpenCode config. Service access
  only via the `service.json` record (url + password) with basic auth.
- One host poller per machine: limits at 120 s slow / 30 s fast,
  stats only on window request. The window half never fetches.
- Pane state files are read-only facts from the companion; stage
  derivation happens here, never stored back.
- Unknown TTL (`ttlMs <= 0`) means no countdown and no cold claim —
  show hit/last-request facts only. Never invent an expiry.
- `tern.d.luau` is generated (`tern plugin types .`) and gitignored.

## Commands

```sh
tern plugin link .
tern plugin list            # must show: opencode-usage ... ready
tern plugin reload
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau host.luau window.luau
```
