-- tern-opencode-usage window half: per-pane cache chrome (status segment,
-- tab countdown, expiry toast), an all-agents canvas, Go windows, and a
-- usage report. Cache facts come from pane state files the tern-opencode
-- companion publishes; Go windows and stats come from the host half's kv.
-- Chrome patterns adapted from horizon-loop/agent-cache-meter's Tern
-- plugin; window/pace arithmetic from anak1n-twelf/opencode-rune-usage.

local ui = tern.ui
local DIR = tern.plugin.data .. "/panes"

local DEFAULTS = {
	segment = { show = true, format = "countdown+hit", clickOpensCanvas = true },
	tabs = { suffix = true, when = "always" },
	toast = { show = true, leadSeconds = 60, skipFocused = true, skipWarmed = true },
	canvas = { open = "beside", refreshSeconds = 1 },
	go = { mode = "remaining" },
}
local CHOICES = {
	["segment.format"] = { "countdown+hit", "countdown" },
	["tabs.when"] = { "always", "near-expiry" },
	["canvas.open"] = { "beside", "tab" },
	["go.mode"] = { "remaining", "used" },
}

local settings = DEFAULTS
local state: { [string]: any } = {}
local tab_agent: { [number]: string } = {}
local warned: { [string]: number } = {}
local last_chrome_sig = ""
local last_agent: string? = nil
local main_canvas: number? = nil
local settings_canvas: number? = nil
local ticks = 0
local stats_gen = 0
local revive: (any) -> ()

local function load_settings()
	local stored = tern.kv.get("settings")
	local out = {}
	for group, defaults in DEFAULTS do
		out[group] = {}
		local src = if type(stored) == "table" and type(stored[group]) == "table" then stored[group] else {}
		for key, default in defaults do
			local v = src[key]
			local allowed = CHOICES[group .. "." .. key]
			local ok = type(v) == type(default) and (not allowed or table.find(allowed, v) ~= nil)
			if type(v) == "number" and v < 0 then
				ok = false
			end
			out[group][key] = if ok then v else default
		end
	end
	settings = out
end

local function save_settings()
	tern.kv.set("settings", settings)
end

local function now_ms(): number
	return os.time() * 1000
end

local function clock(sec: number): string
	sec = math.max(0, math.ceil(sec))
	return string.format("%d:%02d", math.floor(sec / 60), sec % 60)
end

local function elapsed(sec: number): string
	sec = math.max(0, math.floor(sec))
	if sec < 3600 then
		return clock(sec)
	end
	if sec < 86400 then
		return string.format("%dh %02dm", math.floor(sec / 3600), math.floor((sec % 3600) / 60))
	end
	return string.format("%dd %dh", math.floor(sec / 86400), math.floor((sec % 86400) / 3600))
end

local function tokens(n: number): string
	if n >= 1e9 then
		return string.format("%.2fB", n / 1e9)
	end
	if n >= 1e6 then
		return string.format("%.2fM", n / 1e6)
	end
	if n >= 1e3 then
		return string.format("%.1fk", n / 1e3)
	end
	return tostring(math.floor(n))
end

local function stage(s: any): (string, number, string)
	local left = s.expiresAt - now_ms()
	if s.stage == "compacted" or (s.compactedAt ~= nil and s.compactedAt > (s.last.at or 0)) then
		return "compacted", left, "continue"
	end
	if s.ttlMs == nil or s.ttlMs <= 0 then
		return "unknown", left, "continue"
	end
	if left <= 0 then
		return "cold", left, if s.coldAdvice == "compact" then "compact" else "continue"
	end
	if left <= (s.warnLeadSeconds or 60) * 1000 then
		return "expiring", left, "send now"
	end
	return "warm", left, "continue"
end

local TONE = { warm = "success", expiring = "warning", cold = "error", compacted = "accent", unknown = "muted" }
local CHROME_TONE = { warm = "ok", expiring = "warn", cold = "error", compacted = "accent", unknown = "muted" }

local function load(cx: any)
	local live: { [string]: boolean } = {}
	local pcall_ok, agents = pcall(function()
		return cx.agents:list()
	end)
	if pcall_ok and type(agents) == "table" then
		for _, a in agents do
			live[tostring(a.pane)] = true
		end
	end
	local pane_tab: { [string]: number } = {}
	local okp, panes = pcall(function()
		return cx.session:panes()
	end)
	if okp and type(panes) == "table" then
		for _, p in panes do
			if p.tab then
				pane_tab[tostring(p.pane)] = p.tab
			end
		end
	end
	state, tab_agent = {}, {}
	if not tern.fs.exists(DIR) then
		return
	end
	for _, name in tern.fs.list(DIR) do
		local pane = string.match(name, "^([%w_%-]+)%.json$")
		if pane and live[pane] then
			local ok, s = pcall(function()
				return tern.json.decode(tern.fs.read(DIR .. "/" .. name, 262_144))
			end)
			if ok and type(s) == "table" and s.v == 1 then
				s.tab = pane_tab[pane]
				s.paneKey = pane
				state[pane] = s
				if s.tab then
					tab_agent[s.tab] = pane
				end
			end
		end
	end
end

local DAY_MS = 86_400_000
local HOUR_MS = 3_600_000

local function window_start(key: string, resets_at: number): number
	if key == "rolling" then
		return resets_at - 5 * HOUR_MS
	end
	if key == "weekly" then
		return resets_at - 7 * DAY_MS
	end
	local t = os.date("!*t", math.floor(resets_at / 1000))
	local year: number = t.year
	local month: number = t.month - 1
	if month < 1 then
		month += 12
		year -= 1
	end
	local base = os.time({ year = year, month = month, day = math.min(t.day, 28), hour = t.hour, min = t.min, sec = t.sec })
	if type(base) == "number" then
		return base * 1000
	end
	return resets_at - 30 * DAY_MS
end

local function view_windows(): { any }
	local limits = tern.kv.get("limits")
	if type(limits) ~= "table" or type(limits.windows) ~= "table" then
		return {}
	end
	local now = now_ms()
	local out = {}
	for _, key in { "rolling", "weekly", "monthly" } do
		local meter = limits.windows[key]
		if type(meter) == "table" then
			local used = math.clamp(tonumber(meter.percent) or 0, 0, 100)
			local resets_at = tonumber(meter.resetsAt) or now
			local start = window_start(key, resets_at)
			local length = math.max(1, resets_at - start)
			local el = math.clamp((now - start) / length * 100, 0, 100)
			local limited = meter.limited == true
			local pace = if limited then "limited" elseif used < 1 then "idle" elseif used - el > 10 then "ahead" elseif used - el < -10 then "under" else "even"
			local runs_out = nil
			if not limited and used >= 20 and used < 100 and el >= 10 then
				local per_ms = used / math.max(1, now - start)
				local at = now + (100 - used) / per_ms
				if at < resets_at then
					runs_out = at
				end
			end
			local level = if limited or used >= 90 then 2 elseif used >= 75 or (runs_out ~= nil and used >= 50) then 1 else 0
			table.insert(out, {
				key = key,
				used = used,
				left = 100 - used,
				limited = limited,
				resets_at = resets_at,
				pace = pace,
				level = level,
			})
		end
	end
	return out
end

local function tightest(windows: { any }): any
	local best = nil
	for _, w in windows do
		if w.key ~= "monthly" then
			if best == nil or (w.limited and not best.limited) or (w.limited == best.limited and w.level > best.level) or (w.limited == best.limited and w.level == best.level and w.used > best.used) then
				best = w
			end
		end
	end
	return best
end

local function reset_in(w: any): string
	return elapsed((w.resets_at - now_ms()) / 1000)
end

local function focused_pane_key(p: any): string?
	if p == nil then
		return nil
	end
	if state[tostring(p.pane)] then
		return tostring(p.pane)
	end
	if p.tab and tab_agent[p.tab] then
		return tab_agent[p.tab]
	end
	return nil
end

tern.chrome.status(function(p): { any }?
	if not settings.segment.show then
		return nil
	end
	local key = focused_pane_key(p)
	local s = key and state[key]
	if not s then
		return nil
	end
	local st, left = stage(s)
	local text: string
	if st == "cold" then
		text = "cache cold"
	elseif st == "compacted" then
		text = "cache reset by /compact"
	elseif st == "unknown" then
		text = string.format("%.1f%% hit", s.last.hitPct or 0)
	elseif settings.segment.format == "countdown" then
		text = clock(left / 1000)
	else
		text = string.format("%s · %.1f%% hit", clock(left / 1000), s.last.hitPct or 0)
	end
	return {
		{
			text = "⛁ " .. text,
			icon = "database",
			tone = CHROME_TONE[st],
			command = if settings.segment.clickOpensCanvas then "plugin.opencode-usage.open" else nil,
		},
	}
end)

tern.chrome.tab_title(function(tab): string?
	if not settings.tabs.suffix or tab.name then
		return nil
	end
	local key = tab_agent[tab.id]
	local s = key and state[key]
	if not s then
		return nil
	end
	local st, left = stage(s)
	if settings.tabs.when == "near-expiry" and (st == "warm" or st == "compacted" or st == "unknown") then
		return nil
	end
	local suffix = if st == "cold" then "cold" elseif st == "compacted" then "compacted" elseif st == "unknown" then string.format("%.1f%%", s.last.hitPct or 0) else clock(left / 1000)
	return string.format("%s ⛁ %s", tab.name or tab.title or "", suffix)
end)

local function btn(label: string, act: string, opts: any?)
	local props: any = { size = "sm", actions = { click = act } }
	if type(opts) == "table" then
		for k, v in opts do
			props[k] = v
		end
	end
	return ui.button(label, props)
end

local function section_head(title: string, meta: string?)
	local spans: { any } = { ui.span(title, "strong") }
	if meta and meta ~= "" then
		table.insert(spans, ui.span("  " .. meta, "muted"))
	end
	return ui.text(spans)
end

local function processed(t: any): number
	if type(t) ~= "table" then
		return 0
	end
	local c = if type(t.cache) == "table" then t.cache else {}
	return (t.input or 0) + (t.output or 0) + (t.reasoning or 0) + (c.read or 0) + (c.write or 0)
end

local function bucket_totals(data: any): (number, number, number, number)
	local total, cached, uncached, write = 0, 0, 0, 0
	if type(data) ~= "table" or type(data.models) ~= "table" then
		return total, cached, uncached, write
	end
	for _, u in data.models do
		local t = u.tokens or {}
		local c = if type(t.cache) == "table" then t.cache else {}
		total += processed(t)
		cached += c.read or 0
		uncached += t.input or 0
		write += c.write or 0
	end
	return total, cached, uncached, write
end

local RANGES = { day = 24 * HOUR_MS, week = 7 * DAY_MS, month = 30 * DAY_MS, quarter = 90 * DAY_MS }

local function buckets_for(range: string, now: number): { any }
	local span = RANGES[range] or RANGES.month
	local n = if range == "day" then 24 else math.floor(span / DAY_MS)
	local out = {}
	local step = span / n
	for i = 0, n - 1 do
		local from = now - span + i * step
		local to = if i == n - 1 then now else from + step
		table.insert(out, { from = math.floor(from), to = math.floor(to) })
	end
	return out
end

local current_range = "month"

local function request_stats(range: string)
	current_range = range
	local now = now_ms()
	local buckets = buckets_for(range, now)
	stats_gen = math.floor(tern.now())
	tern.kv.set("stats_request", {
		from = math.floor(now - (RANGES[range] or RANGES.month)),
		to = math.floor(now),
		buckets = buckets,
		gen = stats_gen,
	})
	tern.kv.set("limits_request", math.floor(os.time()))
end

local report_mode = "model"

local function numfmt(n: number): string
	local s = tostring(math.floor(n))
	local out = ""
	while #s > 3 do
		out = "," .. string.sub(s, -3) .. out
		s = string.sub(s, 1, -4)
	end
	return s .. out
end

local function share_text(frac: number): string
	if frac * 100 < 0.1 then
		return "<0.1%"
	end
	return string.format("%.1f%%", frac * 100)
end

local function provider_label(pid: string): string
	local folded = if pid == "opencode-go" then "opencode" else pid
	if folded == "opencode" then
		return "OpenCode"
	end
	if folded == "openrouter" then
		return "OpenRouter"
	end
	return folded
end

local function price_of(prices: any, provider_id: string, id: string): any
	if type(prices) ~= "table" then
		return nil
	end
	return prices[provider_id .. "/" .. id]
end

local function list_value(t: any, price: any): number
	if type(price) ~= "table" or type(t) ~= "table" then
		return 0
	end
	local c = if type(t.cache) == "table" then t.cache else {}
	return ((t.input or 0) * price.input + ((t.output or 0) + (t.reasoning or 0)) * price.output + (c.read or 0) * price.cacheRead + (c.write or 0) * price.cacheWrite) / 1e6
end

local function cache_savings(t: any, price: any): number
	if type(price) ~= "table" or type(t) ~= "table" then
		return 0
	end
	local c = if type(t.cache) == "table" then t.cache else {}
	return (c.read or 0) * math.max(0, price.input - price.cacheRead) / 1e6
end

local function report_parts(): { any }
	local stats = tern.kv.get("stats")
	local whole = if type(stats) == "table" then stats.whole else nil
	if type(whole) ~= "table" or type(whole.models) ~= "table" then
		local waiting = if type(stats) == "table" then "Loading usage…" else "No usage data yet — open this canvas once with the service running."
		return { ui.text(ui.span(waiting, "muted")) }
	end
	local prices = if type(stats) == "table" then stats.prices else nil
	local wt = if type(whole.tokens) == "table" then whole.tokens else nil
	local _, cached, uncached, cwrite = bucket_totals(whole)
	if wt then
		local wc = if type(wt.cache) == "table" then wt.cache else {}
		cached = wc.read or cached
		uncached = wt.input or uncached
		cwrite = wc.write or cwrite
	end
	local output = wt and wt.output or 0
	local reasoning = wt and wt.reasoning or 0
	if not wt then
		for _, u in whole.models do
			output += (u.tokens and u.tokens.output) or 0
			reasoning += (u.tokens and u.tokens.reasoning) or 0
		end
	end
	local total = cached + uncached + cwrite + output + reasoning
	local denom = cached + uncached + cwrite
	local hit = if denom > 0 then cached / denom * 100 else 0
	local value, savings = 0, 0
	for _, u in whole.models do
		local price = price_of(prices, (u.model and u.model.providerID) or "", (u.model and u.model.id) or "")
		value += list_value(u.tokens, price)
		savings += cache_savings(u.tokens, price)
	end
	local parts: { any } = {
		ui.stats({
			{ label = "Processed tokens", value = tokens(total) },
			{ label = "Cached input", value = tokens(cached) },
			{ label = "Uncached input", value = tokens(uncached) },
			{ label = "Output", value = tokens(output + reasoning) },
			{ label = "Value at list price", value = string.format("$%.2f", value) },
			{ label = "Cache savings", value = string.format("$%.2f", savings), tone = "success" },
			{ label = "Cache hit rate", value = string.format("%.1f%%", hit), tone = if hit >= 90 then "success" elseif hit < 50 then "warning" else nil },
		}),
	}
	if total > 0 then
		local types = {
			{ label = "Input", value = uncached, token = "warning" },
			{ label = "Cache read", value = cached, token = "success" },
			{ label = "Output", value = output, token = "accent" },
			{ label = "Reasoning", value = reasoning, token = "info" },
		}
		local mparts: { any } = {}
		local legend: { any } = {}
		for _, t in types do
			if t.value > 0 then
				table.insert(mparts, { value = t.value / total, token = t.token, label = t.label .. " " .. tokens(t.value) })
				table.insert(legend, ui.span(" ● ", t.token))
				table.insert(legend, ui.span(t.label .. " ", ""))
				table.insert(legend, ui.span(tokens(t.value), "mono"))
				table.insert(legend, ui.span("  ", ""))
			end
		end
		if cwrite > 0 then
			table.insert(mparts, { value = cwrite / total, token = "muted", label = "Cache write " .. tokens(cwrite) })
			table.insert(legend, ui.span(" ● ", "muted"))
			table.insert(legend, ui.span("Cache write ", ""))
			table.insert(legend, ui.span(tokens(cwrite), "mono"))
		end
		table.insert(parts, section_head("Tokens by type"))
		table.insert(parts, ui.node("meter", { key = "tokens-by-type", value = 1, parts = mparts, size = "md" }))
		table.insert(parts, ui.text(legend))
	end
	if type(stats.buckets) == "table" and #stats.buckets > 1 then
		local by_provider: { [string]: { values: { number }, total: number } } = {}
		for i, b in ipairs(stats.buckets) do
			if type(b) == "table" and type(b.models) == "table" then
				for _, u in b.models do
					local pid = (u.model and u.model.providerID) or "?"
					local key = if pid == "opencode-go" then "opencode" else pid
					local entry = by_provider[key]
					if not entry then
						entry = { values = {}, total = 0 }
						by_provider[key] = entry
					end
					local v = processed(u.tokens)
					entry.values[i] = (entry.values[i] or 0) + v
					entry.total += v
				end
			end
		end
		local keys: { string } = {}
		for key in by_provider do
			table.insert(keys, key)
		end
		table.sort(keys, function(a, b)
			return by_provider[a].total > by_provider[b].total
		end)
		local labels: { string } = {}
		local froms = if type(stats.bucket_froms) == "table" then stats.bucket_froms else {}
		for i = 1, #stats.buckets do
			local from = froms[i]
			labels[i] = if type(from) == "number" then os.date(if current_range == "day" then "%H:00" else "%m-%d", math.floor(from / 1000)) else string.format("%d", i)
		end
		local series: { any } = {}
		local other: { number } = {}
		for idx, key in ipairs(keys) do
			if idx <= 3 then
				local vals: { number } = {}
				for i = 1, #stats.buckets do
					vals[i] = by_provider[key].values[i] or 0
				end
				table.insert(series, { label = key, values = vals })
			else
				for i = 1, #stats.buckets do
					other[i] = (other[i] or 0) + (by_provider[key].values[i] or 0)
				end
			end
		end
		if #keys > 3 then
			table.insert(series, { label = "other", values = other })
		end
		if #series > 0 then
			table.insert(parts, ui.node("chart", {
				key = "report-chart",
				kind = "area",
				size = "md",
				summary = "Processed tokens by provider",
				labels = labels,
				series = series,
			}))
		end
	end
	table.insert(parts, ui.node("row", { key = "breakdown-head", justify = "between", align = "center", gap = "md" }, {
		section_head("Breakdown"),
		ui.node("row", { gap = "xs", align = "center" }, {
			btn("Model", "reportmode=model", { on = report_mode == "model" }),
			btn("Day", "reportmode=day", { on = report_mode == "day" }),
		}),
	}))
	if report_mode == "day" and type(stats.buckets) == "table" then
		local rows: { any } = {}
		local froms = if type(stats.bucket_froms) == "table" then stats.bucket_froms else {}
		for i, b in ipairs(stats.buckets) do
			local btotal, bcached, buncached, bwrite = bucket_totals(b)
			local bdenom = bcached + buncached + bwrite
			local bhit = if bdenom > 0 then bcached / bdenom * 100 else 0
			local bsteps = (type(b) == "table" and type(b.steps) == "number") and b.steps or 0
			if bsteps == 0 and type(b) == "table" and type(b.models) == "table" then
				for _, u in b.models do
					bsteps += u.steps or 0
				end
			end
			local from = froms[i]
			local label = if type(from) == "number" then os.date(if current_range == "day" then "%H:00" else "%Y-%m-%d", math.floor(from / 1000)) else string.format("Day %d", i)
			local frac = if total > 0 then btotal / total else 0
			table.insert(rows, {
				{ ui.span(label, "strong") },
				tokens(btotal),
				numfmt(bsteps),
				string.format("%.1f%%", bhit),
				{ meter = { value = frac, tone = "accent" } },
				share_text(frac),
			})
		end
		table.insert(parts, ui.table({
			{ id = "day", head = "Day", grow = 1, priority = 9 },
			{ id = "tokens", head = "Tokens", align = "end", mono = true, priority = 7 },
			{ id = "steps", head = "Steps", align = "end", mono = true, priority = 6 },
			{ id = "hit", head = "Hit", align = "end", mono = true, priority = 5 },
			{ id = "bar", head = "", priority = 2 },
			{ id = "share", head = "Share", align = "end", mono = true, priority = 8 },
		}, rows))
	else
		local by_model: { [string]: any } = {}
		local order: { string } = {}
		for _, u in whole.models do
			local id = (u.model and u.model.id) or "?"
			local pid = (u.model and u.model.providerID) or ""
			local variant = (u.model and u.model.variant) or "default"
			if not by_model[id] then
				by_model[id] = { id = id, tokens = 0, steps = 0, value = 0, cached = 0, uncached = 0, cwrite = 0, priced = false, free = true, variants = {}, providers = {} }
				table.insert(order, id)
			end
			local g = by_model[id]
			local t = u.tokens or {}
			local c = if type(t.cache) == "table" then t.cache else {}
			g.tokens += processed(t)
			g.steps += u.steps or 0
			g.cached += c.read or 0
			g.uncached += t.input or 0
			g.cwrite += c.write or 0
			g.variants[variant] = (g.variants[variant] or 0) + (u.steps or 0)
			g.providers[pid] = (g.providers[pid] or 0) + processed(t)
			local price = price_of(prices, pid, id)
			if price then
				g.priced = true
				g.value += list_value(t, price)
				if not (price.input == 0 and price.output == 0) then
					g.free = false
				end
				if not g.name then
					g.name = price.name
				end
			end
		end
		table.sort(order, function(a, b)
			return by_model[a].tokens > by_model[b].tokens
		end)
		local rows: { any } = {}
		for rank, id in ipairs(order) do
			local g = by_model[id]
			if #rows >= 12 then
				break
			end
			local denom = g.cached + g.uncached + g.cwrite
			local ghit = if denom > 0 then g.cached / denom * 100 else 0
			local dom_pid = ""
			local dom_n = -1
			for pid, n in g.providers do
				if n > dom_n then
					dom_pid, dom_n = pid, n
				end
			end
			local vlist: { any } = {}
			for variant, steps in g.variants do
				table.insert(vlist, { variant = variant, steps = steps })
			end
			table.sort(vlist, function(a, b)
				return a.steps > b.steps
			end)
			local vparts: { string } = {}
			for _, v in vlist do
				local vname = string.upper(string.sub(v.variant, 1, 1)) .. string.sub(v.variant, 2)
				table.insert(vparts, vname .. " " .. numfmt(v.steps))
			end
			local sub = provider_label(dom_pid) .. " · " .. string.format("%.1f%% cache hit", ghit)
			if #vparts > 0 then
				sub ..= " · variants " .. table.concat(vparts, " · ")
			end
			local frac = if total > 0 then g.tokens / total else 0
			local value_text = if not g.priced then "Unpriced" elseif g.free then "Free" else string.format("$%.2f", g.value)
			local name = g.name or id
			if g.free and g.priced and not string.match(string.lower(name), "free%)?$") then
				name ..= " Free"
			end
			table.insert(rows, {
				{ ui.span(tostring(rank), "muted") },
				{ ui.span(name, "strong"), ui.span("\n" .. sub, "muted") },
				{ meter = { value = frac, tone = "accent" } },
				value_text,
				share_text(frac),
				tokens(g.tokens),
			})
		end
		table.insert(parts, ui.table({
			{ id = "rank", head = "#", priority = 3 },
			{ id = "model", head = "Model", grow = 1, priority = 9 },
			{ id = "bar", head = "", priority = 2 },
			{ id = "value", head = "Value", align = "end", mono = true, priority = 7 },
			{ id = "share", head = "Share", align = "end", mono = true, priority = 8 },
			{ id = "tokens", head = "Tokens", align = "end", mono = true, priority = 6 },
		}, rows))
	end
	if type(whole.tools) == "table" and type(whole.tools.usage) == "table" and #whole.tools.usage > 0 then
		local tools = {}
		for _, u in whole.tools.usage do
			table.insert(tools, u)
		end
		table.sort(tools, function(a, b)
			return (a.calls or 0) > (b.calls or 0)
		end)
		local trows = {}
		for _, u in ipairs(tools) do
			if #trows >= 8 then
				break
			end
			local calls = u.calls or 0
			local rate = if calls > 0 then string.format("%.1f%%", (u.succeeded or 0) / calls * 100) else "—"
			table.insert(trows, {
				{ ui.span(u.name or "?", "strong") },
				tostring(calls),
				rate,
				if u.durationP50 then tostring(u.durationP50) .. " ms" else "—",
			})
		end
		local tt = whole.tools.totals or {}
		table.insert(parts, ui.text(ui.span(string.format("Tools · %s calls · %s succeeded · %s failed", tokens(tt.calls or 0), tokens(tt.succeeded or 0), tokens(tt.failed or 0)), "muted")))
		table.insert(parts, ui.table({
			{ id = "tool", head = "Tool", grow = 1, priority = 9 },
			{ id = "calls", head = "Calls", align = "end", mono = true, priority = 6 },
			{ id = "ok", head = "Ok", align = "end", mono = true, priority = 5 },
			{ id = "p50", head = "p50", align = "end", mono = true, priority = 3 },
		}, trows))
	end
	return parts
end

local PACE_TONE = { limited = "error", ahead = "warning", even = "muted", under = "success", idle = "muted" }

local function main_view(): any
	local stake, saved, read_total = 0, 0, 0
	local count = 0
	local pane_rows: { any } = {}
	local pane_actions: { any } = {}
	for pane, s in state do
		count += 1
		local st, left, advice = stage(s)
		stake += s.prefixTokens or 0
		saved += s.saved or 0
		read_total += (s.totals and s.totals.read) or 0
		local total = math.max(1, s.last.total or 1)
		local expires_cell: any
		if st == "cold" then
			expires_cell = { ui.span("cold", "error") }
		elseif st == "compacted" then
			expires_cell = { ui.span("reset by /compact", "accent") }
		elseif st == "unknown" then
			expires_cell = { ui.span("unknown", "muted") }
		else
			expires_cell = { meter = { value = math.clamp(left / math.max(1, s.ttlMs), 0, 1), tone = TONE[st] } }
		end
		table.insert(pane_rows, {
			{ ui.span(s.label or pane, "strong"), ui.span(" " .. (s.model or ""), "muted") },
			ui.meter_parts_cell({ { (s.last.read or 0) / total, "success" }, { (s.last.write or 0) / total, "accent" }, { (s.last.uncached or 0) / total, "warning" } }),
			string.format("%.1f%%", s.last.hitPct or 0),
			tokens(s.prefixTokens or 0),
			expires_cell,
			if st == "cold" or st == "compacted" or st == "unknown" then { ui.span("—", "muted") } else clock(left / 1000),
			{ ui.span(advice, TONE[st]) },
		})
		local act_btns: { any } = { btn("Focus", "focus=" .. pane) }
		if advice == "compact" then
			table.insert(act_btns, btn("Compact", "compact=" .. pane, { icon = "history", variant = "primary" }))
		end
		table.insert(pane_actions, ui.node("row", { key = "act-" .. pane, justify = "between", align = "center", gap = "sm" }, {
			ui.text({ ui.span(s.label or pane, "strong") }),
			ui.node("row", { gap = "xs", align = "center" }, act_btns),
		}))
	end

	local windows = view_windows()
	local tight = tightest(windows)
	local tiles: { any } = {
		{ label = "Prefix at stake", value = tokens(stake), sub = count .. (if count == 1 then " pane" else " panes") },
		{ label = "Cache read", value = tokens(read_total), sub = "open panes" },
	}
	if saved >= 0.005 then
		table.insert(tiles, { label = "Saved by cache", value = string.format("$%.2f", saved), tone = "success", sub = "list prices" })
	else
		table.insert(tiles, { label = "Open panes", value = tostring(count) })
	end
	if tight then
		local wname = if tight.key == "rolling" then "5h" else tight.key
		table.insert(tiles, {
			label = "Go tightest",
			value = string.format("%d%% used", math.floor(tight.used + 0.5)),
			tone = if tight.level >= 2 then "error" elseif tight.level >= 1 then "warning" else nil,
			sub = string.format("%s · %s · resets in %s", wname, tight.pace, reset_in(tight)),
		})
	end

	local parts: { any } = { ui.stats(tiles) }

	local limits = tern.kv.get("limits")
	if #windows > 0 then
		local updated = ""
		if type(limits) == "table" and type(limits.updated) == "number" then
			updated = "updated " .. os.date("%H:%M", limits.updated)
		end
		table.insert(parts, section_head("OpenCode Go", updated))
		local rows = {}
		for _, w in windows do
			local name = if w.key == "rolling" then "5h" elseif w.key == "weekly" then "weekly" else "monthly"
			table.insert(rows, {
				{ ui.span(name, "strong") },
				string.format("%d%%", math.floor(w.used + 0.5)),
				{ meter = { value = w.used / 100, tone = if w.level >= 2 then "error" elseif w.level >= 1 then "warning" else "success" } },
				{ ui.span(w.pace, PACE_TONE[w.pace] or "muted"), ui.span(" · resets in " .. reset_in(w), "muted") },
			})
		end
		table.insert(parts, ui.table({
			{ id = "window", head = "Window", priority = 6 },
			{ id = "used", head = "Used", align = "end", mono = true, priority = 8 },
			{ id = "bar", head = "", grow = 1, priority = 2 },
			{ id = "pace", head = "Pace", priority = 4 },
		}, rows))
	elseif type(limits) == "table" and limits.error then
		table.insert(parts, section_head("OpenCode Go", "limits unavailable: " .. tostring(limits.error)))
	end

	table.insert(parts, section_head("Panes", if count > 0 then count .. (if count == 1 then " open" else " open") else ""))
	if count == 0 then
		table.insert(parts, ui.node("empty", { key = "panes-empty", icon = "database", title = "No cache state yet",
			text = "Send one prompt in a native OpenCode chat and its cache appears here." }, {}))
	else
		table.insert(parts, ui.table({
			{ id = "agent", head = "Agent", grow = 1, priority = 9 },
			{ id = "split", head = "Last request", priority = 1 },
			{ id = "hit", head = "Hit", align = "end", mono = true, priority = 8 },
			{ id = "prefix", head = "Prefix", align = "end", mono = true, priority = 5 },
			{ id = "exp", head = "Expires", priority = 3 },
			{ id = "left", head = "", align = "end", mono = true, priority = 2 },
			{ id = "advice", head = "Advice", priority = 4 },
		}, pane_rows))
		for _, row in pane_actions do
			table.insert(parts, row)
		end
	end

	local range_btns: { any } = {}
	for _, r in { "day", "week", "month", "quarter" } do
		local label = if r == "day" then "24h" elseif r == "week" then "7d" elseif r == "month" then "30d" else "90d"
		table.insert(range_btns, btn(label, "range=" .. r, { on = current_range == r }))
	end
	table.insert(parts, ui.node("row", { key = "report-head", justify = "between", align = "center", gap = "md" }, {
		section_head("Usage · this computer"),
		ui.node("row", { key = "ranges", gap = "xs", align = "center" }, range_btns),
	}))
	for _, node in report_parts() do
		table.insert(parts, node)
	end

	local h = last_agent and state[last_agent]
	if h and type(h.history) == "table" and #h.history > 0 then
		local series = {}
		for i, r in h.history do
			table.insert(series, { (if r.kind == "warm" then "warm " else "turn ") .. i, r.hitPct or 0 })
		end
		table.insert(parts, section_head("Hit rate", (h.label or last_agent) .. " · last " .. #series .. " requests"))
		table.insert(parts, ui.spark(series))
	end

	return ui.col(parts)
end

local function main_dock()
	return ui.row({
		ui.text(ui.span("Compact asks that pane to run /compact · cache facts from the tern-opencode companion", "muted")),
		btn("Refresh", "refresh"),
		btn("Settings", "settings", { icon = "settings" }),
	})
end

local function setting_row(label: string, controls: { any }): any
	return ui.node("row", { justify = "between", align = "center", gap = "md" }, {
		ui.text({ ui.span(label, "") }),
		ui.node("row", { gap = "xs", align = "center" }, controls),
	})
end

local function toggle_row(label: string, path: string)
	local group, key = string.match(path, "^(%w+)%.(%w+)$")
	local on = settings[group][key] == true
	return setting_row(label, {
		btn(if on then "On" else "Off", "toggle=" .. path, { on = on }),
	})
end

local function enum_row(label: string, path: string)
	local group, key = string.match(path, "^(%w+)%.(%w+)$")
	local controls: { any } = {}
	for _, v in CHOICES[path] do
		table.insert(controls, btn(v, "set=" .. path .. ":" .. v, { on = settings[group][key] == v }))
	end
	return setting_row(label, controls)
end

local function card_rows(rows: { any }): any
	return ui.node("col", { gap = "sm" }, rows)
end

local function settings_view()
	return ui.col({
		ui.text(ui.span("Changes save immediately and apply to every window.", "muted")),
		ui.card("Status line", {
			card_rows({
				toggle_row("Show the cache segment for the focused pane", "segment.show"),
				enum_row("Format", "segment.format"),
				toggle_row("Clicking it opens the canvas", "segment.clickOpensCanvas"),
			}),
		}, { icon = "activity" }),
		ui.card("Tab titles", {
			card_rows({
				toggle_row("Add a cache countdown to tab titles", "tabs.suffix"),
				enum_row("When", "tabs.when"),
			}),
		}, { icon = "tag" }),
		ui.card("Expiry toast", {
			card_rows({
				toggle_row("Warn before a pane's cache expires", "toast.show"),
				toggle_row("Skip the pane you are looking at", "toast.skipFocused"),
			}),
		}, { icon = "bell" }),
		ui.card("OpenCode Go widget", {
			card_rows({
				enum_row("Number reads", "go.mode"),
				ui.text(ui.span("QuotaDeck also shows Go quota — enable this widget or QuotaDeck's OC segment, not both.", "muted")),
			}),
		}, { icon = "gauge" }),
		ui.card("Canvas", {
			card_rows({
				enum_row("Opens", "canvas.open"),
			}),
		}),
	})
end

local function settings_dock()
	return ui.row({ ui.text(ui.span("Saved in plugin kv · every window", "muted")), btn("Reset to defaults", "reset") })
end

local function is_open(cx: any, id: number?)
	return id ~= nil and cx.canvas:get(id) ~= nil
end

local function open_main(cx: any)
	load(cx)
	revive(cx)
	if is_open(cx, main_canvas) then
		cx.canvas:set(main_canvas, { view = main_view(), dock = main_dock() })
		cx.layout:focus(main_canvas)
		return
	end
	main_canvas = cx.canvas:open({
		title = "⛁ OpenCode usage",
		view = main_view(),
		dock = main_dock(),
		about = "Prompt-cache state of every native OpenCode pane, OpenCode Go windows, and local usage totals. Focus switches to a pane; Compact sends it /compact.",
		how = if settings.canvas.open == "tab" then "tab" else "beside",
	})
	tern.kv.set("limits_request", math.floor(os.time()))
	request_stats(current_range)
end

local function open_settings(cx: any)
	if is_open(cx, settings_canvas) then
		cx.canvas:set(settings_canvas, { view = settings_view(), dock = settings_dock() })
		cx.layout:focus(settings_canvas)
		return
	end
	settings_canvas = cx.canvas:open({
		title = "⛁ OpenCode usage · settings",
		view = settings_view(),
		dock = settings_dock(),
		about = "Settings of the OpenCode usage plugin. Each button changes one setting and saves it for every window.",
		how = "beside",
	})
end

local function redraw_settings(cx: any)
	if is_open(cx, settings_canvas) then
		cx.canvas:set(settings_canvas, { view = settings_view() })
	end
	tern.chrome.refresh()
end

tern.command({ id = "open", title = "OpenCode usage: open", icon = "gauge", run = open_main })
tern.command({ id = "settings", title = "OpenCode usage: settings", icon = "settings", run = open_settings })

tern.on("canvas_action", function(ev, cx)
	local act, value = ev.act, ev.value
	if act == "focus" then
		cx.layout:focus(tonumber(value) or value)
	elseif act == "compact" then
		local s = state[tostring(value)]
		if s then
			cx.agents:ask(tonumber(value) or value, "/compact")
			cx:toast("info", "Sent /compact", s.label or nil)
		end
	elseif act == "refresh" then
		tern.kv.set("limits_request", math.floor(os.time()))
		request_stats(current_range)
		load(cx)
		if is_open(cx, main_canvas) then
			cx.canvas:set(main_canvas, { view = main_view() })
		end
	elseif act == "reportmode" then
		report_mode = tostring(value)
		if is_open(cx, main_canvas) then
			cx.canvas:set(main_canvas, { view = main_view() })
		end
	elseif act == "range" then
		request_stats(tostring(value))
		if is_open(cx, main_canvas) then
			cx.canvas:set(main_canvas, { view = main_view() })
		end
	elseif act == "settings" then
		open_settings(cx)
	elseif act == "toggle" then
		local group, key = string.match(value, "^(%w+)%.(%w+)$")
		settings[group][key] = not settings[group][key]
		save_settings()
		redraw_settings(cx)
	elseif act == "set" then
		local group, key, v = string.match(value, "^(%w+)%.(%w+):(.+)$")
		settings[group][key] = v
		save_settings()
		redraw_settings(cx)
	elseif act == "reset" then
		tern.kv.set("settings", nil)
		load_settings()
		redraw_settings(cx)
	else
		return false
	end
	return true
end)

tern.on("focus", function(ev, cx)
	if state[tostring(ev.pane)] then
		last_agent = tostring(ev.pane)
	end
	revive(cx)
end)
tern.on("agent_state", function(_ev, cx)
	revive(cx)
end)
tern.on("window_start", function(cx)
	revive(cx)
end)

local chain = 0
local timer_paused = false

local function work(cx: any)
	local ok, err = pcall(function()
		load_settings()
		load(cx)
		local focused = nil
		local okf, f = pcall(function()
			return cx.session:focused()
		end)
		if okf then
			focused = f
		end
		if focused and state[tostring(focused)] then
			last_agent = tostring(focused)
		end
		if settings.toast.show then
			for pane, s in state do
				local st, left = stage(s)
				local due = (st == "warm" or st == "expiring") and left <= settings.toast.leadSeconds * 1000
				local skip = settings.toast.skipFocused and tostring(pane) == tostring(focused)
				if due and not skip and warned[pane] ~= s.expiresAt then
					warned[pane] = s.expiresAt
					cx:toast(
						"info",
						string.format("%s · cache expires in %d s", s.label or pane, math.ceil(left / 1000)),
						string.format("%s-token prefix · next turn rewrites ≈ $%.2f", tokens(s.prefixTokens or 0), s.rewriteCost or 0)
					)
				end
			end
		end
		ticks += 1
		if is_open(cx, main_canvas) and ticks % math.max(1, math.floor(settings.canvas.refreshSeconds)) == 0 then
			cx.canvas:set(main_canvas, { view = main_view() })
		end
		local limits = tern.kv.get("limits")
		local sig_parts = { tostring(if type(limits) == "table" then limits.updated else 0) }
		local counting = false
		for pane, s in state do
			local st = stage(s)
			table.insert(sig_parts, pane .. ":" .. st)
			if s.ttlMs and s.ttlMs > 0 and (st == "warm" or st == "expiring") then
				counting = true
			end
		end
		local sig = table.concat(sig_parts, ",")
		if counting or sig ~= last_chrome_sig then
			last_chrome_sig = sig
			tern.chrome.refresh()
		end
	end)
	if not ok then
		tern.log.warn("opencode-usage:", err)
	end
end

local function tick(cx: any, gen: number)
	if gen ~= chain then
		return
	end
	if not cx then
		return
	end
	tern.timer(1000, function(next_cx)
		tick(next_cx, gen)
	end)
	work(cx)
end

revive = function(cx: any)
	if timer_paused then
		return
	end
	chain += 1
	tick(cx, chain)
end

tern.on("budget", function(ev, _cx)
	if ev.hook == "timer" then
		timer_paused = ev.state == "paused"
	end
end)

load_settings()
local first = chain
tern.timer(0, function(cx)
	tick(cx, first)
end)
