-- Provider usage: the widget shows the limits of the provider the focused
-- pane's omp session uses (else the newest session's); its card lists every
-- provider's, as `omp usage --json` reports them.

local POLL_MS = 60_000
local PROBE_MS = 15_000

local NAMES = {
	anthropic = "Claude",
	["openai-codex"] = "Codex",
	openai = "OpenAI",
	zai = "Z.ai",
	google = "Gemini",
}

-- Tern's PATH often lacks omp's install directory.
local function find_omp(): string
	local home = tern.getenv("HOME") or ""
	for dir in string.gmatch(tern.getenv("PATH") or "", "[^:]+") do
		if tern.fs.exists(dir .. "/omp") then
			return dir .. "/omp"
		end
	end
	for _, path in { home .. "/.bun/bin/omp", home .. "/.local/bin/omp" } do
		if tern.fs.exists(path) then
			return path
		end
	end
	return "omp"
end

local OMP = find_omp()

-- One provider's accounts (`omp usage` reports) and pooled `capacity`.
-- `stale`: omp couldn't fetch it this time (it lists the provider under
-- accountsWithoutUsage), so these are the last ones it did fetch.
type Provider = { id: string, reports: { any }, capacity: { any }, stale: boolean }

local providers: { [string]: Provider }? = nil
local generated = 0 -- omp's wall-clock ms for the last answer
local fetched = 0 -- tern.now() when it arrived
local failure: string? = nil
local polling = false

local current: string? = nil -- provider of the focused pane's omp session
local probed_cwd: string? = nil

local function name(p: string): string
	return NAMES[p] or p
end

-- Card rows take no icon, so a sheet draws each provider's logo (Tern's own,
-- copied to icons/) before its row's label, picking the row by position.
local LOGOS: { [string]: boolean } = {} -- provider → drawn in currentColor
for _, file in tern.fs.list("icons") do
	local p = string.match(file, "^(.+)%.svg$")
	if p then
		LOGOS[p] = string.find(tern.fs.read("icons/" .. file), "currentColor", 1, true) ~= nil
	end
end
local ROW = ".wgc[data-widget='provider-usage/usage'] .wgc-plugin-row:nth-child(%d)"
local LOGO = "content: ''; display: inline-block; width: 1em; height: 1em; margin-right: 0.4em; vertical-align: -0.15em;"
local BAR = "content: ''; flex: 0 0 100%; height: 3px; border-radius: 2px;"
local sheet = ""

-- Logos before provider rows, and under each limit row a bar filled to `used`.
local function restyle(heads: { { row: number, id: string, stale: boolean } }, bars: { { row: number, used: number, stale: boolean } })
	local rules = {}
	for _, h in heads do
		if h.row > 1 then
			table.insert(rules, string.format(ROW, h.row) .. " { margin-top: 12px; }")
		end
		local mono = LOGOS[h.id]
		if mono ~= nil then
			local img = "url(icons/" .. h.id .. ".svg)"
			local paint = if mono
				then "background-color: currentColor; mask-image: " .. img .. "; mask-size: contain; mask-repeat: no-repeat;"
				else "background-image: " .. img .. "; background-size: contain; background-repeat: no-repeat;"
			local dim = if h.stale then " opacity: 0.5;" else ""
			local label = string.format(ROW, h.row) .. " > .wgc-k"
			table.insert(rules, label .. " { flex-shrink: 0; }")
			table.insert(rules, label .. "::before { " .. LOGO .. " " .. paint .. dim .. " }")
		end
	end
	for _, b in bars do
		local used = math.clamp(b.used, 0, 1)
		local fill = if b.stale then "var(--ink3)" elseif used >= 0.9 then "var(--bad)" elseif used >= 0.75 then "var(--warn)" else "var(--accent)"
		local at = string.format("%.1f%%", used * 100)
		local row = string.format(ROW, b.row)
		table.insert(rules, row .. " { flex-wrap: wrap; row-gap: 3px; padding-bottom: 4px; }")
		table.insert(rules, row .. "::after { " .. BAR .. " background: linear-gradient(to right, " .. fill .. " " .. at .. ", var(--l2) " .. at .. "); }")
	end
	local css = table.concat(rules, "\n")
	if css ~= sheet then
		sheet = css
		tern.timer(0, function()
			tern.css("logos", css)
		end)
	end
end

local function pct(f: number): string
	return math.floor(f * 100 + 0.5) .. "%"
end

local function span(ms: number): string
	local m = math.max(0, math.floor(ms / 60000))
	if m < 60 then
		return m .. "m"
	end
	local h, rest = m // 60, m % 60
	if h < 24 then
		return if rest > 0 then `{h}h{rest}m` else `{h}h`
	end
	local d = h // 24
	return if h % 24 > 0 then `{d}d{h % 24}h` else `{d}d`
end

local function tone(f: number): string?
	if f >= 0.9 then
		return "error"
	elseif f >= 0.75 then
		return "warn"
	end
	return nil
end

-- Keeps each provider's last fetched reports in kv "last", so a provider omp
-- fails to fetch (after Refresh, a restart) still shows them, marked stale.
local function absorb(data: any)
	local saved = tern.kv.get("last")
	if type(saved) ~= "table" then
		saved = {}
	end
	local fresh: { [string]: Provider } = {}
	for _, r in data.reports or {} do
		local p = fresh[r.provider]
		if p == nil then
			p = { id = r.provider, reports = {}, capacity = {}, stale = false }
			for _, c in (data.capacity and data.capacity[r.provider]) or {} do
				table.insert(p.capacity, c)
			end
			fresh[r.provider] = p
		end
		table.insert(p.reports, r)
	end
	for id, p in fresh do
		saved[id] = { reports = p.reports, capacity = p.capacity }
	end
	for _, a in data.accountsWithoutUsage or {} do
		if fresh[a.provider] == nil then
			local old = (providers and providers[a.provider]) or saved[a.provider]
			if old then
				fresh[a.provider] = { id = a.provider, reports = old.reports, capacity = old.capacity, stale = true }
			else
				fresh[a.provider] = { id = a.provider, reports = {}, capacity = {}, stale = true }
			end
		end
	end
	tern.kv.set("last", saved)
	providers = fresh
	generated = data.generatedAt or 0
	fetched = tern.now()
end

local function poll()
	if polling then
		return
	end
	polling = true
	local ok, err = pcall(tern.process.run, { OMP, "usage", "--json" }, { timeout_ms = 30_000 }, function(r)
		polling = false
		if r.status == 0 then
			local decoded, data = pcall(tern.json.decode, r.stdout)
			if decoded and type(data) == "table" then
				absorb(data)
				failure = nil
			else
				failure = "omp usage --json printed no JSON"
			end
		else
			failure = string.match(r.stderr, "[^\n]+") or `omp usage exited {r.status}`
		end
		tern.chrome.refresh()
	end)
	if not ok then
		polling = false
		failure = tostring(err)
		tern.chrome.refresh()
	end
end

local function probe()
	tern.process.run({ "sh", "current.sh", probed_cwd or "" }, { timeout_ms = 10_000 }, function(r)
		local p = string.match(r.stdout, '"provider":"([^"]+)"') or string.match(r.stdout, '"model":"([^"/]+)/')
		if p and p ~= current then
			current = p
			tern.chrome.refresh()
		end
	end)
end

local function poll_loop()
	poll()
	tern.timer(POLL_MS, poll_loop)
end

local function probe_loop()
	probe()
	tern.timer(PROBE_MS, probe_loop)
end

-- Pooled use per window ("5h", "7d"), the fullest meter of each.
local function windows(p: Provider): { { id: string, used: number } }
	local out = {}
	for _, c in p.capacity do
		local used = if (c.accounts or 0) > 0 then (c.usedAccounts or 0) / c.accounts else 0
		local found = false
		for _, w in out do
			if w.id == c.window then
				w.used = math.max(w.used, used)
				found = true
			end
		end
		if not found then
			table.insert(out, { id = c.window, used = used })
		end
	end
	return out
end

local function card(all: { [string]: Provider }): { any }
	local rows, heads, bars = {}, {}, {}
	local list: { Provider } = {}
	for _, p in all do
		table.insert(list, p)
	end
	table.sort(list, function(a, b)
		if (a.id == current) ~= (b.id == current) then
			return a.id == current
		end
		return a.id < b.id
	end)
	local now = generated + (tern.now() - fetched)
	for _, p in list do
		local head = if p.id == current then "accent" else "muted"
		if #p.reports == 0 then
			table.insert(rows, { label = name(p.id), text = "omp has no usage for it", tone = head })
			table.insert(heads, { row = #rows, id = p.id, stale = p.stale })
		end
		for _, r in p.reports do
			local m = r.metadata or {}
			local who = {}
			for _, part in { m.planType, m.email or m.orgName } do
				if type(part) == "string" and part ~= "" then
					table.insert(who, part)
				end
			end
			if p.stale then
				table.insert(who, 1, "last known")
			end
			table.insert(rows, {
				label = name(p.id),
				text = if #who > 0 then table.concat(who, " · ") else "—",
				tone = head,
			})
			table.insert(heads, { row = #rows, id = p.id, stale = p.stale })
			for _, l in r.limits or {} do
				local f = (l.amount and l.amount.usedFraction) or 0
				local text = pct(f) .. " used"
				local resets = l.window and l.window.resetsAt
				if resets then
					text ..= if resets > now then " · resets in " .. span(resets - now) else " · reset since"
				end
				table.insert(rows, {
					label = (l.window and l.window.label) or l.label,
					text = text,
					tone = if p.stale then "muted" else tone(f),
				})
				table.insert(bars, { row = #rows, used = f, stale = p.stale })
			end
		end
	end
	local age = math.floor((tern.now() - fetched) / 60000)
	table.insert(rows, {
		id = "refresh",
		label = "Updated",
		text = failure or (if age < 1 then "just now" else span(age * 60000) .. " ago"),
		tone = if failure then "error" else "muted",
		actions = { { id = "refresh", label = "Refresh" } },
	})
	restyle(heads, bars)
	return rows
end

tern.chrome.widget("usage", {
	name = "Provider usage",
	description = "Limits of the AI provider in use; click for every provider",
	icon = "gauge",
	styles = { "text", "ring", "bar" },
	render = function(pane)
		local cwd = if pane then pane.cwd else ""
		if cwd ~= probed_cwd then
			probed_cwd = cwd
			tern.timer(0, probe)
		end
		local all = providers
		if all == nil then
			return if failure then { text = "usage", tone = "error", title = failure } else nil
		end
		local p = if current then all[current] else nil
		if p == nil then
			return { text = if current then name(current) else "usage", tone = "muted", card = card(all) }
		end
		local parts, top = {}, 0
		for _, w in windows(p) do
			table.insert(parts, `{w.id} {pct(w.used)}`)
			top = math.max(top, w.used)
		end
		return {
			text = if #parts > 0 then `{name(p.id)} {table.concat(parts, " · ")}` else name(p.id),
			icon = "provider:" .. p.id,
			tone = if #parts == 0 or p.stale then "muted" else tone(top),
			value = top,
			card = card(all),
		}
	end,
})

tern.on("widget_action", function(ev, _cx)
	if ev.widget ~= "usage" or ev.act ~= "refresh" then
		return false
	end
	pcall(tern.process.run, { OMP, "usage", "invalidate" }, { timeout_ms = 30_000 }, function()
		poll()
	end)
	return true
end)

poll_loop()
probe_loop()
