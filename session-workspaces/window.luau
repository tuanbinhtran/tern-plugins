-- Session Workspaces: named groups of sessions.
--
-- kv "data"    = { tick, workspaces = { { name, members = { { id, name, seen } } } } }
-- kv "current" = { [window key] = workspace name }
--
-- A member keeps its session's id and name: ids may not survive a daemon
-- restart, so a member whose id is gone is matched again by name (`sync`).
-- `seen` is a counter, not a clock, ordering members by last visit.

local ACTION = "plugin.session-workspaces."
local ICON = "layers"
local MOD = if tern.runtime.os == "macos" then "cmd+alt+shift+" else "ctrl+alt+shift+"

type Member = { id: number, name: string, seen: number }
type Workspace = { name: string, members: { Member } }
type Data = { tick: number, workspaces: { Workspace } }
type Live = { member: Member, session: ManagedSession }

-- This window's workspace, whether the shown session belongs to it, and the
-- last session `focus` saw (pane focus changes within a session are ignored).
local selected: string? = nil
local inside = false
local seen_session: number? = nil

local function load(): Data
	local data = tern.kv.get("data")
	if type(data) ~= "table" then
		return { tick = 0, workspaces = {} }
	end
	data.tick = data.tick or 0
	data.workspaces = data.workspaces or {}
	for _, ws in data.workspaces do
		ws.members = ws.members or {}
	end
	return data
end

local function save(data: Data)
	tern.kv.set("data", data)
end

local function find(data: Data, name: string): (Workspace?, number?)
	for i, ws in data.workspaces do
		if ws.name == name then
			return ws, i
		end
	end
	return nil, nil
end

local function owner(data: Data, id: number): (Workspace?, number?)
	for _, ws in data.workspaces do
		for i, m in ws.members do
			if m.id == id then
				return ws, i
			end
		end
	end
	return nil, nil
end

local function touch(data: Data, m: Member)
	data.tick += 1
	m.seen = data.tick
end

-- Re-pins members to live sessions: by id, else by name among sessions no
-- member holds. True when anything changed.
local function sync(data: Data, sessions: { ManagedSession }): boolean
	local by_id: { [number]: ManagedSession } = {}
	for _, s in sessions do
		by_id[s.id] = s
	end
	local claimed: { [number]: boolean } = {}
	local pending: { Member } = {}
	local changed = false
	for _, ws in data.workspaces do
		for _, m in ws.members do
			local s = by_id[m.id]
			if s then
				claimed[s.id] = true
				if m.name ~= s.name then
					m.name = s.name
					changed = true
				end
			else
				table.insert(pending, m)
			end
		end
	end
	for _, m in pending do
		for _, s in sessions do
			if not claimed[s.id] and s.name == m.name then
				claimed[s.id] = true
				m.id = s.id
				changed = true
				break
			end
		end
	end
	return changed
end

-- `ws`'s members that have a session now, most recently visited first.
local function live(ws: Workspace, sessions: { ManagedSession }): { Live }
	local by_id: { [number]: ManagedSession } = {}
	for _, s in sessions do
		by_id[s.id] = s
	end
	local out: { Live } = {}
	for _, m in ws.members do
		local s = by_id[m.id]
		if s then
			table.insert(out, { member = m, session = s })
		end
	end
	table.sort(out, function(a, b)
		return (a.member.seen or 0) > (b.member.seen or 0)
	end)
	return out
end

-- Puts `session` in `ws`, taking it out of any other workspace.
local function add(data: Data, ws: Workspace, session: ManagedSession)
	local from, i = owner(data, session.id)
	if from and i then
		table.remove(from.members, i)
	end
	local m: Member = { id = session.id, name = session.name, seen = 0 }
	touch(data, m)
	table.insert(ws.members, m)
end

-- Rewrites every window's selection of `old` to `new` (nil forgets it).
local function reselect(old: string, new: string?)
	local current = tern.kv.get("current")
	if type(current) ~= "table" then
		return
	end
	for key, name in current do
		if name == old then
			current[key] = new
		end
	end
	tern.kv.set("current", current)
end

local function set_selected(cx: WindowCx, name: string?)
	if selected == name then
		return
	end
	selected = name
	local current = tern.kv.get("current")
	if type(current) ~= "table" then
		current = {}
	end
	current[cx:window_key()] = name
	tern.kv.set("current", current)
end

-- Follows the shown session: a grouped session selects its workspace; an
-- ungrouped one keeps the selection, shown muted.
local function update(cx: WindowCx, data: Data)
	local before_selected, before_inside = selected, inside
	local ws = owner(data, cx.sessions:current().id)
	if ws then
		set_selected(cx, ws.name)
	elseif selected and find(data, selected) == nil then
		set_selected(cx, nil)
	end
	inside = ws ~= nil and ws.name == selected
	if selected ~= before_selected or inside ~= before_inside then
		tern.chrome.refresh()
	end
end

local function pick(cx: WindowCx, opts: PickOptions, fn: (item: PickItem, cx: WindowCx) -> ())
	cx:pick(opts):next(function(item, err, cx2)
		if err and cx2 then
			cx2:toast("error", "Picker failed", err)
		elseif item and cx2 then
			fn(item, cx2)
		end
	end)
end

local function prompt(cx: WindowCx, opts: PromptOptions, fn: (text: string, cx: WindowCx) -> ())
	cx:prompt(opts):next(function(text, err, cx2)
		if err and cx2 then
			cx2:toast("error", "Prompt failed", err)
		elseif text and cx2 then
			fn(text, cx2)
		end
	end)
end

local function trim(s: string): string
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

-- Shows `ws`: its most recently visited session, else a new one named after it.
local function open(cx: WindowCx, name: string)
	local data = load()
	local ws = find(data, name)
	if ws == nil then
		cx:toast("error", "No workspace " .. name)
		return
	end
	local sessions = cx.sessions:list()
	sync(data, sessions)
	local members = live(ws, sessions)
	set_selected(cx, ws.name)
	if members[1] then
		touch(data, members[1].member)
		save(data)
		seen_session = members[1].session.id
		cx.sessions:switch(members[1].session.id)
	else
		local s = cx.sessions:create({ name = ws.name })
		add(data, ws, s)
		save(data)
		seen_session = s.id
	end
	update(cx, data)
end

local function create_workspace(cx: WindowCx)
	prompt(cx, { placeholder = "New workspace name" }, function(text, cx)
		local name = trim(text)
		if name == "" then
			return
		end
		if find(load(), name) then
			cx:toast("error", "Workspace " .. name .. " already exists")
			return
		end
		local cur = cx.sessions:current()
		pick(cx, {
			placeholder = "Start " .. name .. " with",
			icon = ICON,
			items = {
				{ label = "A new session", icon = "plus", fresh = true },
				{ label = "This session", detail = cur.name, icon = "history", fresh = false },
			},
		}, function(item, cx)
			local data = load()
			if find(data, name) then
				cx:toast("error", "Workspace " .. name .. " already exists")
				return
			end
			local ws: Workspace = { name = name, members = {} }
			table.insert(data.workspaces, ws)
			local session = if item.fresh then cx.sessions:create({ name = name }) else cx.sessions:current()
			add(data, ws, session)
			save(data)
			seen_session = session.id
			set_selected(cx, name)
			update(cx, data)
		end)
	end)
end

local function switch_workspace(cx: WindowCx)
	local data = load()
	local sessions = cx.sessions:list()
	if sync(data, sessions) then
		save(data)
	end
	local items: { PickItem } = {}
	for _, ws in data.workspaces do
		local n = #live(ws, sessions)
		table.insert(items, {
			label = ws.name,
			detail = if n == 1 then "1 session" else n .. " sessions",
			icon = ICON,
			current = ws.name == selected,
			workspace = ws.name,
		})
	end
	table.insert(items, { label = "New workspace…", icon = "folder-plus", group = "Workspace" })
	pick(cx, { items = items, placeholder = "Switch workspace", icon = ICON }, function(item, cx)
		if item.workspace then
			open(cx, item.workspace)
		else
			create_workspace(cx)
		end
	end)
end

local function new_session(cx: WindowCx)
	local name = selected
	if name == nil then
		switch_workspace(cx)
		return
	end
	prompt(cx, { placeholder = "Session name in " .. name .. " (blank: random)" }, function(text, cx)
		local data = load()
		local ws = find(data, name)
		if ws == nil then
			cx:toast("error", "No workspace " .. name)
			return
		end
		local session_name = trim(text)
		local s = cx.sessions:create({ name = if session_name == "" then nil else session_name })
		add(data, ws, s)
		save(data)
		seen_session = s.id
		update(cx, data)
	end)
end

tern.command({
	id = "switch",
	title = "Switch workspace…",
	icon = ICON,
	keys = { MOD .. "y" },
	run = switch_workspace,
})

tern.command({
	id = "sessions",
	title = "Switch session in workspace…",
	icon = ICON,
	keys = { MOD .. "i" },
	run = function(cx)
		local name = selected
		if name == nil then
			switch_workspace(cx)
			return
		end
		local data = load()
		local ws = find(data, name)
		if ws == nil then
			switch_workspace(cx)
			return
		end
		local sessions = cx.sessions:list()
		if sync(data, sessions) then
			save(data)
		end
		local items: { PickItem } = {}
		for _, l in live(ws, sessions) do
			table.insert(items, {
				label = l.session.name,
				detail = if l.session.tabs == 1 then "1 tab" else l.session.tabs .. " tabs",
				icon = "history",
				group = name,
				current = l.session.current,
				id = l.session.id,
			})
		end
		table.insert(items, { label = "New session in " .. name .. "…", icon = "plus", group = "Workspace", act = "new" })
		table.insert(items, { label = "Switch workspace…", icon = ICON, group = "Workspace", act = "switch" })
		pick(cx, { items = items, placeholder = "Sessions in " .. name, icon = ICON }, function(item, cx)
			if item.act == "new" then
				new_session(cx)
			elseif item.act == "switch" then
				switch_workspace(cx)
			else
				local data = load()
				local ws, i = owner(data, item.id)
				if ws and i then
					touch(data, ws.members[i])
					save(data)
				end
				seen_session = item.id
				cx.sessions:switch(item.id)
				update(cx, data)
			end
		end)
	end,
})

tern.command({ id = "new", title = "New workspace…", icon = "folder-plus", run = create_workspace })

tern.command({
	id = "new-session",
	title = "New session in workspace…",
	icon = "plus",
	available = function()
		return selected ~= nil
	end,
	run = new_session,
})

tern.command({
	id = "move",
	title = "Move session to workspace…",
	icon = "folder-go",
	run = function(cx)
		local data = load()
		local cur = cx.sessions:current()
		local from = owner(data, cur.id)
		local items: { PickItem } = {}
		for _, ws in data.workspaces do
			if ws ~= from then
				table.insert(items, { label = ws.name, icon = ICON, workspace = ws.name })
			end
		end
		table.insert(items, { label = "New workspace…", icon = "folder-plus", group = "Workspace" })
		pick(cx, { items = items, placeholder = "Move " .. cur.name .. " to", icon = ICON }, function(item, cx)
			if item.workspace == nil then
				create_workspace(cx)
				return
			end
			local data = load()
			local ws = find(data, item.workspace)
			if ws == nil then
				return
			end
			add(data, ws, cx.sessions:current())
			save(data)
			update(cx, data)
		end)
	end,
})

tern.command({
	id = "remove",
	title = "Remove session from workspace",
	icon = "folder-minus",
	available = function()
		return inside
	end,
	run = function(cx)
		local data = load()
		local cur = cx.sessions:current()
		local ws, i = owner(data, cur.id)
		if ws and i then
			table.remove(ws.members, i)
			save(data)
			cx:toast("info", cur.name .. " left " .. ws.name)
		end
		update(cx, data)
	end,
})

tern.command({
	id = "rename",
	title = "Rename workspace…",
	icon = "pen",
	available = function()
		return selected ~= nil
	end,
	run = function(cx)
		local old = selected
		if old == nil then
			return
		end
		prompt(cx, { value = old, placeholder = "Workspace name" }, function(text, cx)
			local name = trim(text)
			local data = load()
			local ws = find(data, old)
			if name == "" or name == old or ws == nil then
				return
			end
			if find(data, name) then
				cx:toast("error", "Workspace " .. name .. " already exists")
				return
			end
			ws.name = name
			save(data)
			reselect(old, name)
			if selected == old then
				selected = name
			end
			tern.chrome.refresh()
		end)
	end,
})

tern.command({
	id = "delete",
	title = "Delete workspace…",
	icon = "x",
	run = function(cx)
		local items: { PickItem } = {}
		for _, ws in load().workspaces do
			table.insert(items, { label = ws.name, icon = ICON, current = ws.name == selected })
		end
		if #items == 0 then
			cx:toast("info", "No workspaces")
			return
		end
		pick(cx, {
			items = items,
			placeholder = "Delete workspace (its sessions keep running)",
			icon = ICON,
			action = "delete",
		}, function(item, cx)
			local data = load()
			local _, i = find(data, item.label)
			if i then
				table.remove(data.workspaces, i)
				save(data)
			end
			reselect(item.label, nil)
			if selected == item.label then
				selected = nil
			end
			update(cx, data)
			tern.chrome.refresh()
		end)
	end,
})

tern.on("window_start", function(cx)
	local current = tern.kv.get("current")
	local name = if type(current) == "table" then current[cx:window_key()] else nil
	local data = load()
	if type(name) == "string" and find(data, name) then
		selected = name
	end
	if sync(data, cx.sessions:list()) then
		save(data)
	end
	seen_session = cx.sessions:current().id
	update(cx, data)
	tern.chrome.refresh()
end)

tern.on("focus", function(_ev, cx)
	local cur = cx.sessions:current()
	if cur.id == seen_session then
		return
	end
	seen_session = cur.id
	local data = load()
	local ws, i = owner(data, cur.id)
	local changed = false
	if ws == nil then
		changed = sync(data, cx.sessions:list())
		ws, i = owner(data, cur.id)
	end
	if ws and i then
		touch(data, ws.members[i])
		changed = true
	end
	if changed then
		save(data)
	end
	update(cx, data)
end)

tern.on("session_ended", function(ev: SessionEndedEvent, cx)
	local data = load()
	local ws, i = owner(data, ev.session)
	if ws and i then
		table.remove(ws.members, i)
		save(data)
	end
	update(cx, data)
end)

tern.chrome.status(function(_pane)
	if selected == nil then
		return nil
	end
	return { { text = selected, icon = ICON, tone = if inside then nil else "muted", command = ACTION .. "sessions" } }
end)

tern.chrome.window_title(function(win)
	if selected == nil or not inside then
		return nil
	end
	return selected .. " › " .. win.space
end)
