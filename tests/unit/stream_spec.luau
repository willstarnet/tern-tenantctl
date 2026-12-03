--!strict
local t = require("../lib/test")
local fixtures = require("../lib/fixtures")
local fake = require("../lib/ui")
local json = require("../../lens/json")
local output = require("../../lens/output")
local render = require("../../lens/render")
local stream = require("../../lens/stream")
local actions = require("../../lens/actions")
local format = require("../../lens/format")

local describe, it, expect = t.describe, t.it, t.expect
local ui, find, texts, spanText = fake.ui, fake.find, fake.texts, fake.spanText

local NOW = format.parseDate("2026-11-20T12:00:00Z") :: number
local USER = { "troubleshoot", "user", "jane@contoso.com" }
local LIMIT = 4 * 1024 * 1024

-- A run as the lens takes it: events to `live`, every other line kept for the result.
type Run = { live: stream.Live, lines: { string } }

local function feed(lines: { string }, limit: number?): Run
	local r: Run = { live = stream.new(limit or LIMIT), lines = {} }
	for _, line in lines do
		if not stream.take(r.live, line) then
			table.insert(r.lines, line)
		end
	end
	return r
end

-- The first `n` lines of the troubleshoot-user stream: the start event is line 1, its result the last.
local function upTo(n: number): { string }
	return table.move(fixtures.lines("troubleshoot-user.stream"), 1, n, 1, {})
end

local function statuses(p: stream.Progress): { [string]: string }
	local out: { [string]: string } = {}
	for _, s in p.sections do
		out[s.name] = s.status
	end
	return out
end

local function running(lines: { string }): fake.Node
	local r = feed(lines)
	local p = stream.progress(r.live)
	assert(p, "no progress")
	local inv = actions.invocation("tenantctl", USER, nil, nil, p.command)
	return (render.progress :: any)(ui, p, { now = NOW, selected = {} }, { inv = inv, notes = output.notes(r.lines) })
end

local function checkLines(root: fake.Node): { string }
	local out: { string } = {}
	for _, row in find(root, "row") do
		if (row.p :: any) and (row.p :: any).role == "tenantctl.check" then
			table.insert(out, table.concat(texts(row)))
		end
	end
	return out
end

-- The heads of the sections directly under the view: the sections that landed, and the notes.
local function sectionHeads(root: fake.Node): { string }
	local out: { string } = {}
	for _, n in root.c or {} do
		if n.k == "section" then
			table.insert(out, spanText((n.p :: any).head))
		end
	end
	return out
end

describe("stream.progress", function()
	it("is nil until a report names its sections", function()
		expect(stream.progress(feed({ "Signing in…" }).live)).toBeNil()
	end)

	it("lists every section as pending once the report starts", function()
		local p = stream.progress(feed(upTo(1)).live)
		assert(p)
		expect(p.command).toBe("troubleshoot user")
		expect(#p.sections).toBe(9)
		expect(p.sections[1].name).toBe("overview")
		expect(statuses(p).signins).toBe("pending")
		expect(#p.landed).toBe(0)
	end)

	it("marks sections as they land, with their time, data or error", function()
		local p = stream.progress(feed(upTo(4)).live)
		assert(p)
		local s = statuses(p)
		expect(s.overview).toBe("done")
		expect(s.mfa).toBe("done")
		expect(s.risk).toBe("failed")
		expect(s.devices).toBe("pending")
		expect(p.sections[1].ms).toBe(412)
		expect(json.text(json.get(p.sections[1].data, "displayName"))).toBe("Jane Doe")
		local risk = p.sections[4]
		expect(risk.code).toBe("FORBIDDEN")
		expect(risk.message).toBe("Risk detections need Entra ID P2.")
		expect(#p.landed).toBe(2)
	end)

	it("reads only the lines that arrived since the last call", function()
		local lines = fixtures.lines("troubleshoot-user.stream")
		local live = stream.new(LIMIT)
		stream.take(live, lines[1])
		stream.take(live, lines[2])
		local first = stream.progress(live)
		assert(first)
		expect(#live.queued).toBe(0)
		stream.take(live, lines[3])
		local second = stream.progress(live)
		assert(second)
		expect(statuses(second).mfa).toBe("done")
		expect(#second.landed).toBe(2)
	end)

	it("says a section cut off by the time budget is still loading", function()
		local lines = upTo(1)
		table.insert(
			lines,
			'{"event":"section","section":"signins","ms":30001,"data":{"error":{"code":"TIMEOUT","message":"Still loading after 30 s; re-run with --budget 0 to wait for it"}},"command":"troubleshoot user"}'
		)
		local p = stream.progress(feed(lines).live)
		assert(p)
		expect(statuses(p).signins).toBe("timeout")
	end)

	it("skips a line that isn't whole JSON and keeps what came before", function()
		local lines = upTo(3)
		table.insert(lines, '{"event":"section","section":"risk","ms":702,"data":{"err')
		local p = stream.progress(feed(lines).live)
		assert(p)
		expect(statuses(p).mfa).toBe("done")
		expect(statuses(p).risk).toBe("pending")
	end)

	it("keeps no events past its limit, and then says nothing", function()
		local r = feed(upTo(3), 400)
		expect(stream.progress(r.live)).toBeNil()
	end)

	it("takes no lines from output that isn't a stream", function()
		for _, name in { "troubleshoot-user.json", "troubleshoot-user.txt", "devices-list.json" } do
			local lines = fixtures.lines(name)
			local r = feed(lines)
			expect(#r.lines).toBe(#lines)
			expect(stream.progress(r.live)).toBeNil()
		end
	end)
end)

describe("render.progress", function()
	it("heads the view with the command and the record it is about", function()
		local root = running(upTo(1))
		expect(texts(root)[1]).toBe("troubleshoot user  jane@contoso.com")
		expect(texts(root)).toContain("0 of 9 checked")
	end)

	it("lists sections: landed with their time, failed with their code, the rest loading", function()
		local lines = upTo(4)
		table.insert(
			lines,
			'{"event":"section","section":"signins","ms":30001,"data":{"error":{"code":"TIMEOUT","message":"Still loading after 30 s"}},"command":"troubleshoot user"}'
		)
		local root = running(lines)
		local checks = checkLines(root)
		expect(checks[1]).toBe("Overview  412 ms")
		expect(checks[2]).toBe("MFA  655 ms")
		expect(checks[3]).toBe("Sign-ins  still loading")
		expect(checks[4]).toBe("Risk  FORBIDDEN  Risk detections need Entra ID P2.")
		expect(checks[5]).toBe("Devices")
		expect(#find(root, "spinner")).toBe(5)
		expect(texts(root)).toContain("4 of 9 checked")
	end)

	it("shows each landed section under its name, lists as tables", function()
		local root = running(upTo(5))
		expect(sectionHeads(root)).toEqual({ "Overview", "MFA", "Devices  2" })
		local devices = (root.c :: { fake.Node })[6]
		expect(spanText((devices.p :: any).head)).toBe("Devices  2")
		local tbl = find(devices, "table")[1]
		expect((tbl.p :: any).cols[1].head).toBe("Device name")
		expect((devices.p :: any).collapsible).toBe(true)
	end)

	it("keeps stderr lines as notes", function()
		local lines = upTo(2)
		table.insert(lines, 2, "Graph rejected the device filter; applying os client-side.")
		local root = running(lines)
		expect(texts(root)).toContain("Graph rejected the device filter; applying os client-side.")
	end)
end)

describe("output.read stream", function()
	local CASES: { { name: string, args: { string } } } = {
		{ name = "troubleshoot-user", args = USER },
		{ name = "devices-list", args = { "intune", "devices", "list" } },
		{ name = "users-get", args = { "entra", "users", "get", "jane" } },
		{ name = "health-overview", args = { "health", "overview" } },
		{ name = "empty-list", args = { "entra", "users", "list" } },
		{ name = "bitlocker-keys", args = { "intune", "devices", "bitlocker-key", "LAPTOP-0042" } },
		{ name = "group-members", args = { "entra", "groups", "members", "Sales" } },
		{ name = "error-ambiguous", args = { "intune", "devices", "get", "WS-PF3" } },
		{ name = "error-not-found", args = { "entra", "users", "get", "nobody@contoso.com" } },
		{ name = "error-forbidden", args = { "intune", "devices", "list" } },
		{ name = "confirm-wipe", args = { "intune", "devices", "wipe", "LAPTOP-0042" } },
	}

	it("reads the same result as the JSON a terminal prints, and draws it the same", function()
		for _, c in CASES do
			local pretty = output.read(fixtures.lines(`{c.name}.json`), c.args)
			local streamed = output.read(fixtures.lines(`{c.name}.stream`), c.args)
			assert(pretty and streamed, c.name)
			expect(streamed).toEqual(pretty)
			local inv = actions.invocation("tenantctl", c.args, nil, nil, pretty.command)
			local opts = { now = NOW, selected = {}, opened = {}, inv = inv }
			expect((render.render :: any)(ui, streamed, opts)).toEqual((render.render :: any)(ui, pretty, opts))
		end
	end)

	it("reads the lines the lens keeps, without the events", function()
		local r = feed(fixtures.lines("troubleshoot-user.stream"))
		expect(#r.lines).toBe(1)
		local doc = output.read(r.lines, USER)
		assert(doc)
		expect(doc.kind).toBe("success")
		expect(doc.command).toBe("troubleshoot user")
		expect(json.text(json.get(doc.data, "verdict"))).toContain("2 problems for jane@contoso.com")
	end)

	it("keeps stderr lines as notes", function()
		local lines = fixtures.lines("troubleshoot-user.stream")
		table.insert(lines, 3, "Exchange Online: falling back to Graph for mailbox settings.")
		local doc = output.read(lines, USER)
		assert(doc)
		expect(doc.notes).toEqual({ "Exchange Online: falling back to Graph for mailbox settings." })
	end)

	it("reads errors and confirmations", function()
		local err = output.read(fixtures.lines("error-forbidden.stream"), { "intune", "devices", "list" })
		assert(err)
		expect(err.kind).toBe("error")
		expect(err.code).toBe("FORBIDDEN")
		local confirm = output.read(fixtures.lines("confirm-wipe.stream"), { "intune", "devices", "wipe", "x" })
		assert(confirm)
		expect(confirm.kind).toBe("confirm")
		expect(confirm.rerun).toBe("tenantctl intune devices wipe LAPTOP-0042 --confirm c0nf1rm-t0k3n")
	end)

	it("reads nothing from a run cut off before its result", function()
		expect(output.read(upTo(4), USER)).toBeNil()
		local cut = upTo(10)
		cut[10] = string.sub(cut[10], 1, 80)
		expect(output.read(cut, USER)).toBeNil()
	end)
end)
