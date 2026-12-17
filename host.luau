-- tern-opencode-usage host half: the one poller for this machine. Reads the
-- running opencode service record (url/password, never auth.json), fetches
-- Go windows and range stats, and publishes both to tern.kv for the window
-- half. Limits poll slow (120 s) and fast (30 s) while the canvas is open.

local SLOW = 120
local FAST = 30
local TICK_MS = 10_000

local function home(): string
	return tern.getenv("HOME") or tern.getenv("USERPROFILE") or ""
end

local function service()
	local xdg = tern.getenv("XDG_STATE_HOME")
	local path = if xdg and xdg ~= "" then xdg .. "/opencode/service.json" else home() .. "/.local/state/opencode/service.json"
	local ok, text = pcall(tern.fs.read, path, 65_536)
	if not ok or type(text) ~= "string" then
		return nil
	end
	local okj, rec = pcall(tern.json.decode, text)
	if not okj or type(rec) ~= "table" or type(rec.url) ~= "string" or rec.url == "" then
		return nil
	end
	local user = tern.getenv("OPENCODE_SERVER_USERNAME") or "opencode"
	if user == "" then
		user = "opencode"
	end
	return { url = (rec.url:gsub("/+$", "")), password = rec.password or "", user = user }
end

local function fetch_json(svc: any, path: string, done: (any?, string?) -> ())
	local headers: { [string]: string } = { Accept = "application/json", ["User-Agent"] = "tern-opencode-usage" }
	if svc.password ~= "" then
		headers.Authorization = "Basic " .. tern.base64.encode(svc.user .. ":" .. svc.password)
	end
	local ok, err = pcall(tern.fetch, svc.url .. path, { method = "GET", headers = headers, timeout_ms = 15_000 }, function(res)
		if res.error then
			done(nil, res.error)
			return
		end
		if res.status ~= 200 then
			done(nil, "HTTP " .. tostring(res.status))
			return
		end
		local okj, value = pcall(tern.json.decode, res.body)
		if not okj then
			done(nil, "invalid JSON")
			return
		end
		done(value, nil)
	end)
	if not ok then
		done(nil, tostring(err))
	end
end

local fetching_limits = false
local last_limits_at = 0
local last_limits_fast_at = 0
local go_windows: any = nil

do
	local prev = tern.kv.get("limits")
	if type(prev) == "table" then
		go_windows = prev.windows
	end
end

local function refresh_limits(force_fast: boolean)
	if fetching_limits then
		return
	end
	local svc = service()
	if not svc then
		return
	end
	fetching_limits = true
	local now = os.time()
	local want_at = tonumber(tern.kv.get("limits_request")) or 0
	if want_at > last_limits_fast_at then
		last_limits_fast_at = want_at
	end
	local fast = force_fast or (now - last_limits_fast_at < FAST * 2)
	local interval = if fast then FAST else SLOW
	if now - last_limits_at < interval then
		fetching_limits = false
		return
	end
	fetch_json(svc, "/api/experimental/usage/limits", function(value, err)
		fetching_limits = false
		last_limits_at = os.time()
		local prev = tern.kv.get("limits")
		if type(value) == "table" and type(value.data) == "table" then
			go_windows = value.data.go
			tern.kv.set("limits", { windows = go_windows, updated = os.time() })
			tern.chrome.refresh()
		elseif type(prev) == "table" then
			prev.error = err or "request failed"
			tern.kv.set("limits", prev)
		else
			tern.kv.set("limits", { error = err or "request failed", updated = os.time() })
		end
	end)
end

local stats_busy = false

local function fetch_prices(svc: any, models: { any }, done: (any) -> ())
	local need: { [string]: boolean } = {}
	for _, u in models do
		local m = u.model or {}
		if m.providerID and m.id then
			need[m.providerID .. "/" .. m.id] = true
		end
	end
	fetch_json(svc, "/api/model", function(value)
		local list = nil
		if type(value) == "table" then
			list = if type(value.data) == "table" then value.data elseif type(value.models) == "table" then value.models else nil
		end
		if type(list) ~= "table" then
			done(nil)
			return
		end
		local prices: { [string]: any } = {}
		for _, m in list do
			local key = tostring(m.providerID or "") .. "/" .. tostring(m.id or "")
			if need[key] and type(m.cost) == "table" and #m.cost > 0 then
				local tier = m.cost[1]
				for _, c in m.cost do
					if c.tier == nil then
						tier = c
						break
					end
				end
				local cache = if type(tier.cache) == "table" then tier.cache else {}
				prices[key] = {
					name = m.name or m.id,
					input = tier.input or 0,
					output = tier.output or 0,
					cacheRead = cache.read or tier.cache_read or 0,
					cacheWrite = cache.write or tier.cache_write or 0,
				}
			end
		end
		done(prices)
	end)
end

local function refresh_stats()
	if stats_busy then
		return
	end
	local req = tern.kv.get("stats_request")
	if type(req) ~= "table" or type(req.gen) ~= "number" then
		return
	end
	tern.kv.set("stats_request", nil)
	local svc = service()
	if not svc then
		return
	end
	stats_busy = true
	local gen: number = req.gen
	local buckets: { any } = if type(req.buckets) == "table" then req.buckets else {}
	local results: { any } = {}
	local pending = 1
	local whole: any = nil
	local prices: any = nil
	local function settle()
		pending -= 1
		if pending > 0 then
			return
		end
		stats_busy = false
		local cur = tern.kv.get("stats_request")
		if type(cur) == "table" and cur.gen ~= gen then
			return
		end
		local froms = {}
		for i, b in ipairs(buckets) do
			froms[i] = b.from
		end
		tern.kv.set("stats", { gen = gen, whole = whole, buckets = results, bucket_froms = froms, prices = prices, updated = os.time() })
	end
	fetch_json(svc, string.format("/api/experimental/session/stats?from=%d&to=%d&tools=detail", math.floor(req.from or 0), math.floor(req.to or 0)), function(value)
		if type(value) == "table" then
			whole = value.data
		end
		if type(whole) == "table" and type(whole.models) == "table" and #whole.models > 0 then
			pending += 1
			fetch_prices(svc, whole.models, function(p)
				prices = p
				settle()
			end)
		end
		settle()
	end)
	for i, b in ipairs(buckets) do
		pending += 1
		local idx: number = i
		fetch_json(svc, string.format("/api/experimental/session/stats?from=%d&to=%d&tools=none", math.floor(b.from or 0), math.floor(b.to or 0)), function(value)
			if type(value) == "table" and type(value.data) == "table" then
				results[idx] = value.data
			else
				results[idx] = false
			end
			settle()
		end)
	end
end

local function tick()
	refresh_limits(false)
	refresh_stats()
	tern.timer(TICK_MS, tick)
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

local function go_mode(): string
	local s = tern.kv.get("settings")
	if type(s) == "table" and type(s.go) == "table" and s.go.mode == "used" then
		return "used"
	end
	return "remaining"
end

tern.chrome.widget("go", {
	name = "OpenCode Go",
	description = "Tighter of the OpenCode Go 5-hour and weekly windows; monthly in the text.",
	icon = "gauge",
	styles = { "ring", "bar", "graph", "text" },
	render = function(): any?
		if type(go_windows) ~= "table" then
			return nil
		end
		local now = os.time() * 1000
		local card = {}
		local tight = nil
		local monthly = nil
		for _, key in { "rolling", "weekly", "monthly" } do
			local meter = go_windows[key]
			if type(meter) == "table" then
				local used = math.clamp(tonumber(meter.percent) or 0, 0, 100)
				local limited = meter.limited == true
				local resets_at = tonumber(meter.resetsAt) or now
				local start = window_start(key, resets_at)
				local el = math.clamp((now - start) / math.max(1, resets_at - start) * 100, 0, 100)
				local pace = if limited then "limited" elseif used < 1 then "idle" elseif used - el > 10 then "ahead" elseif used - el < -10 then "under" else "even"
				local level = if limited or used >= 90 then 2 elseif used >= 75 then 1 else 0
				local w = { key = key, used = used, left = 100 - used, limited = limited, pace = pace, level = level, resets_at = resets_at }
				if key == "monthly" then
					monthly = w
				elseif tight == nil or (w.limited and not tight.limited) or (w.limited == tight.limited and w.level > tight.level) or (w.limited == tight.limited and w.level == tight.level and w.used > tight.used) then
					tight = w
				end
				local secs = math.max(0, math.floor((resets_at - now) / 1000))
				local reset = if secs < 3600 then string.format("%dm", math.floor(secs / 60)) elseif secs < 86400 then string.format("%dh %02dm", math.floor(secs / 3600), math.floor((secs % 3600) / 60)) else string.format("%dd %dh", math.floor(secs / 86400), math.floor((secs % 86400) / 3600))
				table.insert(card, {
					label = key,
					text = string.format("%d%% used · %s · resets in %s", math.floor(used + 0.5), pace, reset),
					tone = if level >= 2 then "error" elseif level >= 1 then "warn" else nil,
				})
			end
		end
		if tight == nil then
			return nil
		end
		local shown_w = monthly or tight
		local shown = if shown_w.limited then (if go_mode() == "used" then 100 else 0) elseif go_mode() == "used" then shown_w.used else shown_w.left
		return {
			text = string.format("Go %d%%", math.floor(shown + 0.5)),
			value = tight.used / 100,
			command = "plugin.opencode-usage.open",
			card = card,
		}
	end,
})

refresh_limits(true)
tern.timer(TICK_MS, tick)
