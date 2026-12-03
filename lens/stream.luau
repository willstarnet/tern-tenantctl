--!strict
-- How far a tenantctl report has got while it runs, from its `--stream` output: the sections it
-- checks (the `start` event) and each one as it lands (a `section` event with its value, or the
-- error it failed with). Each event is one line of JSON; the result follows them on one line of
-- its own, which output.luau reads once the run ends.

local json = require("./json")
type Value = json.Value

export type Section = {
	name: string,
	-- "pending" | "done" | "failed" | "timeout" (tenantctl stopped waiting for it)
	status: string,
	-- when it landed, in ms after the report started
	ms: number?,
	-- failed and timeout: the error
	code: string?,
	message: string?,
	-- done: its value, before the report shapes it
	data: Value?,
}

export type Progress = {
	-- the report (`troubleshoot user`)
	command: string?,
	-- in the order the report named them
	sections: { Section },
	-- the done ones, in the order they landed
	landed: { Section },
}

-- One run's events: the lines taken and not read yet, and what they said so far.
export type Live = {
	queued: { string },
	bytes: number,
	-- past this many bytes of events nothing more is read
	limit: number,
	progress: Progress?,
}

-- Whether `line` is an event: tenantctl writes each as an object whose first member is `event`.
local function isEvent(line: string): boolean
	return string.sub(line, 1, 10) == '{"event":"'
end

local function new(limit: number): Live
	return { queued = {}, bytes = 0, limit = limit, progress = nil }
end

-- Keeps `line` when it is an event, and says whether it was; other lines are the caller's.
local function take(live: Live, line: string): boolean
	if not isEvent(line) then
		return false
	end
	live.bytes += #line + 1
	if live.bytes <= live.limit then
		table.insert(live.queued, line)
	end
	return true
end

local function find(p: Progress, name: string): Section?
	for _, s in p.sections do
		if s.name == name then
			return s
		end
	end
	return nil
end

local function unland(p: Progress, s: Section)
	local i = table.find(p.landed, s)
	if i then
		table.remove(p.landed, i)
	end
end

-- Applies one decoded event. A section before any `start` is ignored; a later `start` (a report
-- checking in phases) adds its sections, and sets one it names again back to pending.
local function apply(p: Progress?, ev: Value): Progress?
	local kind = json.text(json.get(ev, "event"))
	local command = json.text(json.get(ev, "command"))
	if kind == "start" then
		local names = json.get(ev, "sections")
		local list: { Value } = if names and names.kind == "array" then names.items :: { Value } else {}
		local out: Progress = p or { command = command, sections = {}, landed = {} }
		out.command = command or out.command
		for _, item in list do
			local name = json.text(item)
			if name then
				local s = find(out, name)
				if s then
					unland(out, s)
					s.status, s.ms, s.code, s.message, s.data = "pending", nil, nil, nil, nil
				else
					table.insert(out.sections, { name = name, status = "pending" })
				end
			end
		end
		return out
	end
	local name = json.text(json.get(ev, "section"))
	if kind ~= "section" or p == nil or name == nil then
		return p
	end
	local s = find(p, name)
	if s == nil then
		local added: Section = { name = name, status = "pending" }
		table.insert(p.sections, added)
		s = added
	end
	local section = s :: Section
	unland(p, section)
	local ms = json.get(ev, "ms")
	section.ms = if ms and ms.kind == "number" then ms.n else nil
	local data = json.get(ev, "data")
	-- a failed section is `{"error": {"code", "message"}}`, as tenantctl settles it
	local keys = if data and data.kind == "object" then data.keys :: { string } else {}
	local err = if #keys == 1 and keys[1] == "error" then json.get(data, "error") else nil
	if err and err.kind == "object" then
		section.code = json.text(json.get(err, "code")) or "ERROR"
		section.message = json.text(json.get(err, "message"))
		section.status = if section.code == "TIMEOUT" then "timeout" else "failed"
		section.data = nil
	else
		section.status, section.code, section.message = "done", nil, nil
		section.data = data or json.NULL
		table.insert(p.landed, section)
	end
	return p
end

-- What the events taken so far say: nil before a report's `start`, or once they passed the limit
-- (the view then stays raw, as for any output too large to read). Reads only the lines taken since
-- the last call; a line that isn't whole JSON is skipped.
local function progress(live: Live): Progress?
	if live.bytes > live.limit then
		return nil
	end
	for _, line in live.queued do
		local ev = json.decode(line)
		if ev and ev.kind == "object" then
			live.progress = apply(live.progress, ev)
		end
	end
	table.clear(live.queued)
	return live.progress
end

return {
	isEvent = isEvent,
	new = new,
	take = take,
	progress = progress,
}
