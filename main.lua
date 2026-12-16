--[[
  WexHub Finder  v1.0.0  (2026-12-16)
  Steal a Brainrot: server finder, server hopper, scanner bot and auto joiner.
  Single file for Delta (Android) and other UNC-style executors.

  Modes
    FINDER   scan the current server, hop to the next public server until a brainrot
             passes the filter, then stop, mark it (ESP) and notify.
    SCANNER  bot mode for alt accounts: scan, report everything above "report min"
             to your relay server (and/or Discord webhook), hop, repeat forever.
    JOINER   listen to the relay feed and auto join the best matching server,
             then verify the brainrot is really there.

  Every build-dependent game value lives in GAME below, with where it came from.
  Nothing in GAME was measured on today's game build: use Info -> "Diagnostický dump"
  once in the game to confirm the paths (see README).
]]

--------------------------------------------------------------------------------
-- User config (change here if you want; most of it is also in the GUI)
--------------------------------------------------------------------------------
local CONFIG = {
	SCRIPT_FILE = "WexHubFinder.lua", -- file in the executor workspace, re-run after every hop
	SCRIPT_URL = "",                  -- optional raw URL instead of SCRIPT_FILE (loadstring(HttpGet))
	DATA_DIR = "WexHubFinder",        -- folder for settings/state/dumps in the executor workspace
	ALLOW_OTHER_PLACES = false,       -- true = run even if PlaceId is not Steal a Brainrot
	RESUME_WINDOW = 600,              -- seconds: resume an active mode after a hop only if saved this recently
	SETTLE_MIN = 2.5,                 -- seconds to keep rescanning after joining before trusting the result
	SETTLE_MAX = 9,                   -- hard cap on settle time
	SCAN_STEP = 0.75,                 -- seconds between settle rescans
	PLOTS_WAIT = 15,                  -- seconds to wait for the plots folder after joining
	TELEPORT_TIMEOUT = 20,            -- seconds without TeleportInitFailed before trying the next server
	RESTRICTED_STRIKES = 3,           -- consecutive "Unauthorized/773" failures before giving up
	VISITED_TTL = 3600,               -- seconds a visited server stays skipped
	VISITED_MAX = 2000,
	TRIED_TTL = 900,                  -- joiner: do not rejoin the same server for this long
	SERVER_PAGES = 5,                 -- pages of 100 servers before the list restarts
	POLL_INTERVAL = 1.0,              -- joiner: relay polling interval when WebSocket is unavailable
	WS_RETRY = 30,                    -- seconds between WebSocket connect attempts
	FEED_MAX = 30,
	FEED_MAX_AGE = 180,               -- seconds before a feed entry is dropped from the list
	WEBHOOK_INTERVAL = 1.5,           -- seconds between Discord webhook posts
	REPORT_MAX_ITEMS = 12,
	ESP_MAX = 10,
	STREAM_ASSIST = true,             -- if StreamingEnabled, ask the engine to stream around each plot
}

--------------------------------------------------------------------------------
-- Build-dependent game data (single source of truth)
--------------------------------------------------------------------------------
local GAME = {
	-- PlaceId: public server list API answered for this id (stored copy 2026-12-15),
	-- and multiple public Steal a Brainrot scripts check the same id.
	PLACE_ID = 109983668079237,
	-- Server size: server list API showed maxPlayers = 8 (2026-12-15). Informational only.
	MAX_PLAYERS_SEEN = 8,
	-- Instance names: taken from public Steal a Brainrot scripts (2025-2026).
	-- NOT measured on the current build. The scanner also runs a generic search
	-- (any BillboardGui with a "$x/s" label) so a renamed path degrades, not breaks.
	PATHS = {
		PLOTS = "Plots",                                     -- workspace.Plots (public scripts)
		PLOT_SIGN = "PlotSign",                              -- plot owner sign (public scripts)
		YOUR_BASE = "YourBase",                              -- PlotSign.YourBase.Enabled = own plot (public scripts)
		SIGN_LABEL = { "SurfaceGui", "Frame", "TextLabel" }, -- owner text, "Name's Base" / "Empty Base" (public scripts)
		PODIUMS = "AnimalPodiums",                           -- plot.AnimalPodiums.<n> (public scripts)
		OVERHEAD_PATH = { "Base", "Spawn", "Attachment", "AnimalOverhead" }, -- podium -> BillboardGui (public scripts)
		LABEL_NAME = "DisplayName",                          -- (public scripts)
		LABEL_RARITY = "Rarity",                             -- (public scripts)
		LABEL_MUTATION = "Mutation",                         -- (public scripts)
		LABEL_GEN = "Generation",                            -- UNVERIFIED name; generic "$x/s" match is the fallback
		LABEL_STOLEN = "Stolen",                             -- UNVERIFIED, informational only
		MOVING = "MovingAnimals",                            -- shop conveyor brainrots (public scripts)
		EXTRA_ROOTS = { "Debris" },                          -- UNVERIFIED extra roots for the generic search
	},
	-- Used only by the name heuristic when the DisplayName label is missing.
	RARITY_WORDS = { "common", "rare", "epic", "legendary", "mythic", "brainrot god", "secret", "og" },
}

local unpack = unpack or table.unpack

--------------------------------------------------------------------------------
-- Core: pure logic, no Roblox globals. Testable outside the game.
--------------------------------------------------------------------------------
local Core = {}
Core.VERSION = "1.0.0"

local SUFFIX = { [""] = 1, K = 1e3, M = 1e6, B = 1e9, T = 1e12, Q = 1e15, QA = 1e15, QI = 1e18, SX = 1e21 }

function Core.trim(s)
	if type(s) ~= "string" then return "" end
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Core.stripRich(s)
	if type(s) ~= "string" then return "" end
	return Core.trim((s:gsub("<[^>]->", "")))
end

local function finite(n)
	return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end
Core.finite = finite

local function applySuffix(num, suf)
	local n = tonumber(num)
	local m = SUFFIX[suf]
	if not n or not m then return nil end
	local v = n * m
	if not finite(v) or v < 0 then return nil end
	return v
end

-- "10M", "1.5b", "$250K", "1,200" -> number. nil if not an amount.
function Core.parseAmount(text)
	if type(text) == "number" then
		if finite(text) and text >= 0 then return text end
		return nil
	end
	local s = Core.stripRich(text):upper():gsub("[,%s_]", "")
	s = s:gsub("^%$", "")
	local num, suf = s:match("^([%d%.]+)(%a*)$")
	if not num then return nil end
	return applySuffix(num, suf)
end

-- "$1.5M/s", "+$12K/s", "1,234/s" -> per-second number. nil if the text has no rate.
function Core.parseRate(text)
	local s = Core.stripRich(text):upper():gsub("[,%s_]", "")
	local num, suf = s:match("%$?([%d%.]+)(%a*)/S")
	if not num then return nil end
	return applySuffix(num, suf)
end

local function trimNum(x)
	local s = string.format("%.2f", x)
	s = s:gsub("0+$", ""):gsub("%.$", "")
	return s
end

local UNITS = { { 1e21, "Sx" }, { 1e18, "Qi" }, { 1e15, "Qa" }, { 1e12, "T" }, { 1e9, "B" }, { 1e6, "M" }, { 1e3, "K" } }
function Core.formatAmount(n)
	if not finite(n) then return "?" end
	for _, u in ipairs(UNITS) do
		if n >= u[1] then return "$" .. trimNum(n / u[1]) .. u[2] end
	end
	return "$" .. trimNum(n)
end

-- Plot sign text -> owner name or nil for an empty base.
function Core.parseOwner(text)
	local s = Core.stripRich(text)
	if s == "" then return nil end
	local l = s:lower()
	if l:find("empty", 1, true) then return nil end
	local o = s:match("^(.-)'s [Bb]ase") or s:match("^(.-)\226\128\153s [Bb]ase")
	if o and o ~= "" then return o end
	return s
end

function Core.split(s, sep)
	local out = {}
	if type(s) ~= "string" or s == "" then return out end
	local pattern = "([^" .. sep .. "]+)"
	for part in s:gmatch(pattern) do
		local t = Core.trim(part)
		if t ~= "" then table.insert(out, t) end
	end
	return out
end

function Core.splitList(s)
	local out = {}
	for _, v in ipairs(Core.split(s, ",")) do table.insert(out, v:lower()) end
	return out
end

local function containsAny(hay, list)
	for _, w in ipairs(list) do
		if hay:find(w, 1, true) then return true end
	end
	return false
end

function Core.isGuid(s)
	return type(s) == "string" and s:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

function Core.fmtId(n)
	if type(n) == "string" then return n end
	if not finite(n) then return "0" end
	return string.format("%.0f", n)
end

function Core.joinLink(placeId, jobId)
	return "https://www.roblox.com/games/start?placeId=" .. Core.fmtId(placeId) .. "&gameInstanceId=" .. tostring(jobId)
end

-- Raw filter settings (strings from the GUI) -> compiled filter.
function Core.compileFilter(raw)
	raw = raw or {}
	return {
		minGen = Core.parseAmount(raw.minGen) or 0,
		maxGen = Core.parseAmount(raw.maxGen) or 0,
		minPlayers = tonumber(raw.minPlayers) or 0,
		maxPlayers = tonumber(raw.maxPlayers) or 99,
		include = Core.splitList(raw.include),
		exclude = Core.splitList(raw.exclude),
		mutations = Core.splitList(raw.mutations),
		rarities = Core.splitList(raw.rarities),
		ignoreUnknown = raw.ignoreUnknown == true,
	}
end

function Core.matchFilter(item, f)
	if type(item) ~= "table" or not finite(item.gen) then return false end
	if item.gen < (f.minGen or 0) then return false end
	if (f.maxGen or 0) > 0 and item.gen > f.maxGen then return false end
	local name = type(item.name) == "string" and item.name:lower() or ""
	if f.ignoreUnknown and (name == "" or name == "?" or name:find("unknown", 1, true)) then return false end
	if #f.include > 0 and not containsAny(name, f.include) then return false end
	if #f.exclude > 0 and containsAny(name, f.exclude) then return false end
	if #f.mutations > 0 then
		local m = type(item.mutation) == "string" and item.mutation:lower() or ""
		if not containsAny(m, f.mutations) then return false end
	end
	if #f.rarities > 0 then
		local r = type(item.rarity) == "string" and item.rarity:lower() or ""
		if not containsAny(r, f.rarities) then return false end
	end
	return true
end

function Core.findMatches(items, f)
	local out = {}
	for _, it in ipairs(items or {}) do
		if Core.matchFilter(it, f) then table.insert(out, it) end
	end
	table.sort(out, function(a, b) return a.gen > b.gen end)
	return out
end

function Core.serverOk(players, f)
	players = tonumber(players)
	if not players then return false end
	return players >= (f.minPlayers or 0) and players <= (f.maxPlayers or 99)
end

-- Server list entries -> candidates to hop to, best first.
-- opts: currentJob, visited (jobId -> ts), minPlayers, maxPlayers, order ("most"|"least"|"random")
function Core.serverCandidates(list, opts)
	opts = opts or {}
	local cur = type(opts.currentJob) == "string" and opts.currentJob:lower() or ""
	local visited = opts.visited or {}
	local out = {}
	for _, s in ipairs(list or {}) do
		if type(s) == "table" and Core.isGuid(s.id) then
			local id = s.id:lower()
			local playing = tonumber(s.playing) or 0
			local maxP = tonumber(s.maxPlayers) or 0
			if id ~= cur and not visited[id] and maxP > 0 and playing < maxP
				and playing >= (opts.minPlayers or 0) and playing <= (opts.maxPlayers or 99) then
				table.insert(out, { id = id, playing = playing, maxPlayers = maxP })
			end
		end
	end
	if opts.order == "least" then
		table.sort(out, function(a, b) return a.playing < b.playing end)
	else
		table.sort(out, function(a, b) return a.playing > b.playing end)
	end
	return out
end

-- Drop entries older than ttl, then the oldest beyond maxCount. Returns remaining count.
function Core.pruneTimes(map, now, ttl, maxCount)
	local keep = {}
	for k, t in pairs(map) do
		if type(t) ~= "number" or now - t > ttl then
			map[k] = nil
		else
			table.insert(keep, { k = k, t = t })
		end
	end
	if maxCount and #keep > maxCount then
		table.sort(keep, function(a, b) return a.t < b.t end)
		for i = 1, #keep - maxCount do map[keep[i].k] = nil end
		return maxCount
	end
	return #keep
end

local function cleanStr(v, max)
	if type(v) ~= "string" then return nil end
	v = Core.trim(v:gsub("%c", ""))
	if v == "" then return nil end
	return v:sub(1, max)
end

-- Relay feed entry -> validated finding or nil, reason.
function Core.normalizeFinding(r)
	if type(r) ~= "table" then return nil, "not a table" end
	if not Core.isGuid(r.jobId) then return nil, "bad jobId" end
	local gen = tonumber(r.gen)
	if not finite(gen) or gen < 0 or gen > 1e24 then return nil, "bad gen" end
	local players = tonumber(r.players) or -1
	local maxP = tonumber(r.maxPlayers) or 0
	if players < 0 or players > 100 or maxP < 0 or maxP > 100 then return nil, "bad players" end
	local age = tonumber(r.ageMs) or 0
	if not finite(age) or age < 0 then age = 0 end
	return {
		id = tonumber(r.id) or 0,
		jobId = r.jobId:lower(),
		gen = gen,
		genText = cleanStr(r.genText, 32),
		name = cleanStr(r.name, 64) or "?",
		mutation = cleanStr(r.mutation, 32),
		rarity = cleanStr(r.rarity, 32),
		players = players,
		maxPlayers = maxP,
		ageMs = age,
	}
end

----------------------------------------------------------------- scanner
local function safeGet(inst, prop)
	local ok, v = pcall(function() return inst[prop] end)
	if ok then return v end
	return nil
end
Core.safeGet = safeGet

local function isA(inst, class)
	local ok, r = pcall(function() return inst:IsA(class) end)
	return ok and r == true
end

local function findPath(root, path)
	local cur = root
	for i = 1, #path do
		if not cur then return nil end
		cur = cur:FindFirstChild(path[i])
	end
	return cur
end
Core.findPath = findPath

local function isRarityWord(text)
	local l = text:lower()
	for _, w in ipairs(GAME.RARITY_WORDS) do
		if l == w then return true end
	end
	return false
end

-- Read every visible TextLabel under an overhead gui.
function Core.readOverhead(gui, P)
	local labels, texts = {}, {}
	for _, d in ipairs(gui:GetDescendants()) do
		if isA(d, "TextLabel") then
			local txt = Core.stripRich(safeGet(d, "Text"))
			if safeGet(d, "Visible") ~= false and txt ~= "" then
				if labels[d.Name] == nil then labels[d.Name] = txt end
				table.insert(texts, { name = d.Name, text = txt })
			end
		end
	end
	local genText = labels[P.LABEL_GEN]
	local gen = genText and Core.parseRate(genText) or nil
	if not gen then
		genText = nil
		for _, t in ipairs(texts) do
			local v = Core.parseRate(t.text)
			if v then gen, genText = v, t.text break end
		end
	end
	local name = labels[P.LABEL_NAME]
	if not name then
		for _, t in ipairs(texts) do
			if t.name ~= P.LABEL_RARITY and t.name ~= P.LABEL_MUTATION and t.name ~= P.LABEL_STOLEN
				and not t.text:find("%$") and not t.text:find("%d") and not isRarityWord(t.text) then
				name = t.text
				break
			end
		end
	end
	return {
		name = name,
		gen = gen,
		genText = genText,
		rarity = labels[P.LABEL_RARITY],
		mutation = labels[P.LABEL_MUTATION],
		stolen = labels[P.LABEL_STOLEN] ~= nil,
		labelCount = #texts,
	}
end

function Core.hasRateLabel(gui)
	for _, d in ipairs(gui:GetDescendants()) do
		if isA(d, "TextLabel") and safeGet(d, "Visible") ~= false and Core.parseRate(safeGet(d, "Text")) then
			return true
		end
	end
	return false
end

function Core.readPlot(plot, ctx)
	local P = ctx.paths
	local sign = plot:FindFirstChild(P.PLOT_SIGN)
	local mine, owner = false, nil
	if sign then
		local yb = sign:FindFirstChild(P.YOUR_BASE)
		if yb and safeGet(yb, "Enabled") == true then mine = true end
		local lbl = findPath(sign, P.SIGN_LABEL)
		if lbl then owner = Core.parseOwner(safeGet(lbl, "Text")) end
	end
	if owner and ctx.localNames and ctx.localNames[owner:lower()] then mine = true end
	return { owner = owner, mine = mine }
end

local function plotOf(inst, plotsFolder)
	if not plotsFolder or not inst then return nil end
	local cur, guard = inst, 0
	while cur and guard < 64 do
		local parent = cur.Parent
		if parent == plotsFolder then return cur end
		cur, guard = parent, guard + 1
	end
	return nil
end

local function ancestorNamed(inst, name, stopAt)
	local cur, guard = inst, 0
	while cur and cur ~= stopAt and guard < 64 do
		if cur.Name == name then return cur end
		cur, guard = cur.Parent, guard + 1
	end
	return nil
end

local function podiumOf(inst, P)
	local cur, guard = inst, 0
	while cur and guard < 64 do
		local parent = cur.Parent
		if parent and parent.Name == P.PODIUMS then return cur end
		cur, guard = parent, guard + 1
	end
	return nil
end

-- ctx: workspace, paths, localNames (lowercase name -> true), includeOwn, includeConveyor
function Core.scan(ctx)
	local P = ctx.paths
	local ws = ctx.workspace
	local res = {
		items = {}, plots = 0, plotsOwned = 0, overheads = 0, unparsed = 0, ignored = 0,
		skippedOwn = 0, skippedConveyor = 0, known = 0, generic = 0, hasPlots = false,
	}
	local plotsFolder = ws:FindFirstChild(P.PLOTS)
	res.hasPlots = plotsFolder ~= nil
	local seen, plotInfo = {}, {}

	local function infoFor(plot)
		if not plot then return nil end
		local i = plotInfo[plot]
		if not i then
			i = Core.readPlot(plot, ctx)
			plotInfo[plot] = i
		end
		return i
	end

	local function add(gui, plot, podium, strategy)
		if seen[gui] then return end
		seen[gui] = true
		res.overheads = res.overheads + 1
		local o = Core.readOverhead(gui, P)
		if not o.gen then res.unparsed = res.unparsed + 1 return end
		if strategy == "generic" and o.labelCount < 2 then res.ignored = res.ignored + 1 return end
		if not plot and not ctx.includeConveyor then res.skippedConveyor = res.skippedConveyor + 1 return end
		local info = infoFor(plot)
		if info and info.mine and not ctx.includeOwn then res.skippedOwn = res.skippedOwn + 1 return end
		res[strategy] = res[strategy] + 1
		table.insert(res.items, {
			name = o.name or "?",
			gen = o.gen,
			genText = o.genText,
			rarity = o.rarity,
			mutation = o.mutation,
			stolen = o.stolen,
			owner = info and info.owner or nil,
			mine = info and info.mine or false,
			plot = plot and plot.Name or nil,
			conveyor = plot == nil,
			overhead = gui,
			podium = podium,
			strategy = strategy,
		})
	end

	-- Strategy A: known path from public scripts.
	if plotsFolder then
		for _, plot in ipairs(plotsFolder:GetChildren()) do
			res.plots = res.plots + 1
			local info = infoFor(plot)
			if info.owner then res.plotsOwned = res.plotsOwned + 1 end
			local podiums = plot:FindFirstChild(P.PODIUMS)
			if podiums then
				for _, podium in ipairs(podiums:GetChildren()) do
					local gui = findPath(podium, P.OVERHEAD_PATH)
					if gui then add(gui, plot, podium, "known") end
				end
			end
		end
	end

	-- Strategy B: any BillboardGui with a "$x/s" label (survives renamed paths).
	local roots = {}
	if plotsFolder then table.insert(roots, plotsFolder) end
	for _, n in ipairs(P.EXTRA_ROOTS or {}) do
		local r = ws:FindFirstChild(n)
		if r then table.insert(roots, r) end
	end
	if ctx.includeConveyor then
		local m = ws:FindFirstChild(P.MOVING)
		if m then table.insert(roots, m) end
	end
	for _, root in ipairs(roots) do
		for _, d in ipairs(root:GetDescendants()) do
			if not seen[d] and isA(d, "BillboardGui") then
				local adornee = safeGet(d, "Adornee")
				local plot = plotOf(d, plotsFolder) or plotOf(adornee, plotsFolder)
				local onSign = plot and ancestorNamed(d, P.PLOT_SIGN, plot)
				if not onSign and Core.hasRateLabel(d) then
					local podium = podiumOf(d, P) or (adornee and podiumOf(adornee, P)) or nil
					add(d, plot, podium, "generic")
				end
			end
		end
	end

	table.sort(res.items, function(a, b) return a.gen > b.gen end)
	return res
end

if rawget(_G, "__WEXFINDER_TEST") then return Core end

--------------------------------------------------------------------------------
-- Runtime (Roblox + executor)
--------------------------------------------------------------------------------
local ENV = (type(getgenv) == "function" and getgenv()) or _G
if ENV.__WEXFINDER_RUNNING then
	local api = ENV.__WEXFINDER_RUNNING
	if type(api) == "table" and type(api.showGui) == "function" then pcall(api.showGui) end
	return
end
-- Claim the slot before any yield: autoexec + queue_on_teleport may start two copies at once.
ENV.__WEXFINDER_RUNNING = { starting = true }

if not game:IsLoaded() then game.Loaded:Wait() end

local Players = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local UIS = game:GetService("UserInputService")
local StarterGui = game:GetService("StarterGui")

local LP = Players.LocalPlayer
while not LP do
	task.wait(0.1)
	LP = Players.LocalPlayer
end

if game.PlaceId ~= GAME.PLACE_ID and not CONFIG.ALLOW_OTHER_PLACES then
	ENV.__WEXFINDER_RUNNING = nil
	pcall(function()
		StarterGui:SetCore("SendNotification", { Title = "WexHub Finder", Text = "Tohle není Steal a Brainrot (PlaceId " .. Core.fmtId(game.PlaceId) .. ").", Duration = 6 })
	end)
	return
end

-------------------------------------------------- executor capabilities
local function pick(...)
	for i = 1, select("#", ...) do
		local v = select(i, ...)
		if type(v) == "function" then return v end
	end
	return nil
end
local function field(t, k)
	if type(t) == "table" then return t[k] end
	return nil
end

local REQUEST = pick(field(syn, "request"), field(http, "request"), http_request, field(fluxus, "request"), request)
local QUEUE = pick(field(syn, "queue_on_teleport"), queue_on_teleport, queueonteleport)
local CLIP = pick(setclipboard, toclipboard, field(Clipboard, "set"))
local WS_CONNECT = pick(field(WebSocket, "connect"), field(field(syn, "websocket"), "connect"))
local HUI = pick(gethui, get_hidden_gui)
local FS = {
	write = pick(writefile), read = pick(readfile), isfile = pick(isfile),
	makefolder = pick(makefolder), isfolder = pick(isfolder),
}

local function yn(v) return v and "ano" or "ne" end
local function execName()
	if type(identifyexecutor) == "function" then
		local ok, n, v = pcall(identifyexecutor)
		if ok and n then return tostring(n) .. (v and (" " .. tostring(v)) or "") end
	end
	return "?"
end

-------------------------------------------------- small helpers
local Conns = {}
local function connect(sig, fn)
	local c = sig:Connect(fn)
	table.insert(Conns, c)
	return c
end

local function jencode(t)
	local ok, v = pcall(function() return HttpService:JSONEncode(t) end)
	if ok then return v end
	return nil
end
local function jdecode(s)
	if type(s) ~= "string" or s == "" then return nil end
	local ok, v = pcall(function() return HttpService:JSONDecode(s) end)
	if ok then return v end
	return nil
end
local function urlEncode(s)
	local ok, v = pcall(function() return HttpService:UrlEncode(s) end)
	if ok and v then return v end
	return (tostring(s):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", string.byte(c)) end))
end
local function clamp(x, a, b)
	if x < a then return a end
	if x > b then return b end
	return x
end
local function clip(s)
	if not CLIP then return false end
	return (pcall(CLIP, s))
end

local Log = { lines = {} }
local function log(msg)
	local line = os.date("%H:%M:%S") .. "  " .. tostring(msg)
	table.insert(Log.lines, line)
	if #Log.lines > 80 then table.remove(Log.lines, 1) end
	print("[WexFinder] " .. tostring(msg))
	Log.dirty = true
end

local function http(opts)
	opts.Method = opts.Method or "GET"
	if REQUEST then
		local ok, res = pcall(REQUEST, opts)
		if ok and type(res) == "table" then return res.Body, tonumber(res.StatusCode) or 0 end
		if not ok then return nil, 0, tostring(res) end
	end
	if opts.Method == "GET" then
		local ok, body = pcall(function() return game:HttpGet(opts.Url) end)
		if ok then return body, 200 end
		return nil, 0, tostring(body)
	end
	return nil, 0, "executor nemá request()"
end

-------------------------------------------------- storage
local Store = {}
function Store.ok() return FS.write ~= nil and FS.read ~= nil and FS.isfile ~= nil end
function Store.path(n) return CONFIG.DATA_DIR .. "/" .. n end
function Store.ensure()
	if FS.makefolder and FS.isfolder then
		pcall(function()
			if not FS.isfolder(CONFIG.DATA_DIR) then FS.makefolder(CONFIG.DATA_DIR) end
		end)
	end
end
function Store.load(n)
	if not Store.ok() then return nil end
	local ok, data = pcall(function()
		local p = Store.path(n)
		if not FS.isfile(p) then return nil end
		return jdecode(FS.read(p))
	end)
	if ok and type(data) == "table" then return data end
	return nil
end
function Store.save(n, t)
	if not Store.ok() then return false end
	Store.ensure()
	local s = jencode(t)
	if not s then return false end
	return (pcall(FS.write, Store.path(n), s))
end
function Store.writeText(n, text)
	if not Store.ok() then return false end
	Store.ensure()
	return (pcall(FS.write, Store.path(n), text))
end

local function deepMerge(dst, src)
	if type(src) ~= "table" then return dst end
	for k, v in pairs(src) do
		if type(v) == "table" and type(dst[k]) == "table" then
			if next(dst[k]) == nil then
				dst[k] = v -- empty default = free-form map (visited, tried): take it whole
			else
				deepMerge(dst[k], v)
			end
		elseif dst[k] ~= nil and type(v) == type(dst[k]) then
			dst[k] = v
		end
	end
	return dst
end

local Settings = {
	filter = {
		minGen = "10M", maxGen = "", minPlayers = 0, maxPlayers = 8,
		include = "", exclude = "", mutations = "", rarities = "", ignoreUnknown = false,
	},
	includeOwn = false,
	includeConveyor = false,
	order = "most",      -- most | least | random
	hopDelay = 1.0,
	relayUrl = "",
	relayToken = "",
	webhookUrl = "",
	webhookMin = "10M",
	reportMin = "1M",
	autoJoin = true,
	joinMaxAge = 45,
	espOnFound = true,
	notify = true,
}
deepMerge(Settings, Store.load("settings.json"))
local Filter = Core.compileFilter(Settings.filter)

local function saveSettings()
	Filter = Core.compileFilter(Settings.filter)
	Store.save("settings.json", Settings)
end

local State = {
	mode = "idle", updatedAt = 0, placeId = "0",
	visited = {}, tried = {},
	pending = "", joinTarget = { jobId = "", name = "", gen = 0 },
	stats = { scanned = 0, hops = 0, found = 0, reported = 0 },
}
deepMerge(State, Store.load("state.json"))
local nowT = os.time()
Core.pruneTimes(State.visited, nowT, CONFIG.VISITED_TTL, CONFIG.VISITED_MAX)
Core.pruneTimes(State.tried, nowT, CONFIG.TRIED_TTL, 500)

local function saveState()
	State.updatedAt = os.time()
	State.placeId = Core.fmtId(game.PlaceId)
	Store.save("state.json", State)
end

local localNames = {}
localNames[LP.Name:lower()] = true
if type(LP.DisplayName) == "string" then localNames[LP.DisplayName:lower()] = true end

-------------------------------------------------- runtime state
local Runtime = {
	alive = true, mode = "idle", sub = "idle", arrivedDone = false, paused = false,
	lastScan = nil, found = nil, lastCandidate = nil, relayState = "-",
}

local resume = State.mode ~= "idle"
	and (os.time() - (tonumber(State.updatedAt) or 0)) <= CONFIG.RESUME_WINDOW
	and tostring(State.placeId) == Core.fmtId(game.PlaceId)
Runtime.mode = resume and State.mode or "idle"
if not resume then State.mode = "idle" end

local Gui = {}       -- filled below
local refresh        -- forward declaration: GUI refresh

local function setMode(m)
	Runtime.mode = m
	Runtime.arrivedDone = false
	Runtime.paused = false
	Runtime.sub = (m == "idle") and "idle" or "start"
	State.mode = m
	saveState()
	if refresh then refresh() end
end

local function notify(title, text)
	if not Settings.notify then return end
	pcall(function() StarterGui:SetCore("SendNotification", { Title = title, Text = text, Duration = 7 }) end)
end

-------------------------------------------------- reload after teleport
local function reloadCode()
	if CONFIG.SCRIPT_URL ~= "" then
		return string.format("loadstring(game:HttpGet(%q))()", CONFIG.SCRIPT_URL)
	end
	return string.format("if isfile and isfile(%q) then loadstring(readfile(%q))() end", CONFIG.SCRIPT_FILE, CONFIG.SCRIPT_FILE)
end

local function canAutoContinue()
	if not QUEUE then return false end
	if CONFIG.SCRIPT_URL ~= "" then return true end
	if not FS.isfile then return false end
	local ok, r = pcall(FS.isfile, CONFIG.SCRIPT_FILE)
	return ok and r == true
end

local function queueReload()
	if QUEUE then pcall(QUEUE, reloadCode()) end
end

-------------------------------------------------- server list pool
local Pool = { byId = {}, list = {}, cursor = nil, pages = 0, backoff = 0, backoffUntil = 0 }

function Pool.fetch()
	if os.clock() < Pool.backoffUntil then return false, "429 (čekám)" end
	if Pool.pages >= CONFIG.SERVER_PAGES or (Pool.pages > 0 and not Pool.cursor) then
		Pool.byId, Pool.list, Pool.cursor, Pool.pages = {}, {}, nil, 0
	end
	local sortOrder = (Settings.order == "least") and "Asc" or "Desc"
	local url = "https://games.roblox.com/v1/games/" .. Core.fmtId(game.PlaceId)
		.. "/servers/Public?sortOrder=" .. sortOrder .. "&limit=100&excludeFullGames=true"
	if Pool.cursor then url = url .. "&cursor=" .. urlEncode(Pool.cursor) end
	local body, status, err = http({ Url = url, Method = "GET" })
	if status == 429 then
		Pool.backoff = (Pool.backoff > 0) and math.min(Pool.backoff * 2, 60) or 4
		Pool.backoffUntil = os.clock() + Pool.backoff
		return false, "429"
	end
	local data = jdecode(body)
	if type(data) ~= "table" or type(data.data) ~= "table" then
		return false, "server list HTTP " .. tostring(status) .. (err and (" " .. err) or "")
	end
	Pool.backoff = 0
	Pool.cursor = (type(data.nextPageCursor) == "string" and data.nextPageCursor ~= "") and data.nextPageCursor or nil
	Pool.pages = Pool.pages + 1
	local added = 0
	for _, s in ipairs(data.data) do
		if type(s) == "table" and Core.isGuid(s.id) then
			local id = s.id:lower()
			local e = Pool.byId[id]
			if e then
				e.playing, e.maxPlayers = s.playing, s.maxPlayers
			else
				e = { id = id, playing = s.playing, maxPlayers = s.maxPlayers }
				Pool.byId[id] = e
				table.insert(Pool.list, e)
				added = added + 1
			end
		end
	end
	return true, added
end

function Pool.next()
	local function cands()
		return Core.serverCandidates(Pool.list, {
			currentJob = game.JobId, visited = State.visited,
			minPlayers = Filter.minPlayers, maxPlayers = Filter.maxPlayers, order = Settings.order,
		})
	end
	local c = cands()
	local tries = 0
	while #c < 3 and tries < 2 do
		local ok, why = Pool.fetch()
		if not ok then
			if #c == 0 then return nil, why end
			break
		end
		c = cands()
		tries = tries + 1
	end
	if #c == 0 then return nil, "žádné volné servery" end
	if Settings.order == "random" then return c[math.random(1, math.min(#c, 25))] end
	return c[1]
end

-------------------------------------------------- teleport
local TP = { failed = nil, strikes = 0 }

connect(TeleportService.TeleportInitFailed, function(player, result, msg)
	if player ~= LP then return end
	TP.failed = { result = tostring(result), msg = tostring(msg or "") }
end)

function TP.classify(f)
	local r = (f.result .. " " .. f.msg):lower()
	if r:find("unauthorized", 1, true) or r:find("restricted", 1, true) or r:find("773", 1, true) then return "restricted" end
	if r:find("flood", 1, true) then return "flooded" end
	if r:find("isteleporting", 1, true) or r:find("already", 1, true) then return "busy" end
	if r:find("full", 1, true) or r:find("772", 1, true) then return "full" end
	if r:find("ended", 1, true) or r:find("notfound", 1, true) or r:find("not found", 1, true)
		or r:find("771", 1, true) or r:find("770", 1, true) then return "gone" end
	return "other"
end

-- Returns only on failure (a successful teleport ends this client session).
function TP.go(jobId)
	TP.failed = nil
	State.pending = jobId
	saveState()
	queueReload()
	local ok, err = pcall(function() TeleportService:TeleportToPlaceInstance(game.PlaceId, jobId, LP) end)
	if not ok then
		local kind = TP.classify({ result = "error", msg = tostring(err) })
		return false, kind, tostring(err)
	end
	local t0 = os.clock()
	while os.clock() - t0 < CONFIG.TELEPORT_TIMEOUT do
		if TP.failed then return false, TP.classify(TP.failed), TP.failed.msg end
		if not Runtime.alive then return false, "stopped", "" end
		task.wait(0.2)
	end
	return false, "timeout", "bez odpovědi"
end

local function onBlocked(cand)
	local link = cand and Core.joinLink(game.PlaceId, cand.id) or ""
	if link ~= "" then clip(link) end
	setMode("idle")
	Runtime.sub = "blocked"
	log("Teleport z klienta je blokovaný (Unauthorized / 773) " .. CONFIG.RESTRICTED_STRIKES .. "x po sobě.")
	log("Odkaz na poslední server je ve schránce: otevři ho v prohlížeči. Když nejde ani ten, hra servery uzamkla a auto hop tady nepojede.")
	notify("Teleport blokován", "Hra odmítá teleport z klienta (773).")
end

-- Shared by FINDER, SCANNER and manual joins. Returns "ok"-less: it returns after a failure.
local function handleTeleportFailure(kind, msg, cand)
	log("Teleport selhal: " .. tostring(kind) .. (msg and msg ~= "" and (" (" .. msg .. ")") or ""))
	if kind == "restricted" then
		TP.strikes = TP.strikes + 1
		if TP.strikes >= CONFIG.RESTRICTED_STRIKES then
			onBlocked(cand)
			return "blocked"
		end
	else
		TP.strikes = 0
	end
	if kind == "flooded" then return 8 end
	if kind == "busy" then return 3 end
	if kind == "timeout" then return 1 end
	return Settings.hopDelay
end

local function hopAttempt()
	Runtime.sub = "hop"
	local cand, why = Pool.next()
	if not cand then
		log("Nemám kam skočit: " .. tostring(why))
		task.wait((tostring(why):find("429", 1, true)) and 6 or 3)
		return
	end
	State.visited[cand.id] = os.time()
	Runtime.lastCandidate = cand
	log(string.format("Skok -> %s... (%d/%d hráčů)", cand.id:sub(1, 8), math.floor(tonumber(cand.playing) or 0), math.floor(tonumber(cand.maxPlayers) or 0)))
	local _, kind, msg = TP.go(cand.id)
	if kind == "stopped" then return end
	local delay = handleTeleportFailure(kind, msg, cand)
	if delay ~= "blocked" then task.wait(delay) end
end

-------------------------------------------------- scanning
local function scanNow()
	local ctx = {
		workspace = workspace, paths = GAME.PATHS, localNames = localNames,
		includeOwn = Settings.includeOwn, includeConveyor = Settings.includeConveyor,
	}
	local ok, res = pcall(Core.scan, ctx)
	if not ok then
		log("Chyba skenu: " .. tostring(res))
		return nil
	end
	Runtime.lastScan = res
	Gui.resultsDirty = true
	return res
end

local function streamAssist()
	if not CONFIG.STREAM_ASSIST or Core.safeGet(workspace, "StreamingEnabled") ~= true then return end
	local plots = workspace:FindFirstChild(GAME.PATHS.PLOTS)
	if not plots then return end
	local n = 0
	for _, plot in ipairs(plots:GetChildren()) do
		n = n + 1
		if n > 12 then break end
		pcall(function() LP:RequestStreamAroundAsync(plot:GetPivot().Position, 2) end)
	end
end

local function scanSettled()
	local deadline = os.clock() + CONFIG.PLOTS_WAIT
	while Runtime.alive and not workspace:FindFirstChild(GAME.PATHS.PLOTS) and os.clock() < deadline do
		task.wait(0.25)
	end
	streamAssist()
	local t0 = os.clock()
	local best, stable, lastCount = nil, 0, -1
	while Runtime.alive do
		local r = scanNow()
		if r then
			if not best or r.overheads > best.overheads or (r.overheads == best.overheads and #r.items > #best.items) then
				best = r
			end
			if r.overheads == lastCount then stable = stable + 1 else stable = 0 end
			lastCount = r.overheads
		end
		local elapsed = os.clock() - t0
		if (elapsed >= CONFIG.SETTLE_MIN and stable >= 2) or elapsed >= CONFIG.SETTLE_MAX then break end
		task.wait(CONFIG.SCAN_STEP)
	end
	if best then
		Runtime.lastScan = best
		Gui.resultsDirty = true
	end
	return best
end

local function describeTop(r)
	local top = r and r.items[1]
	if not top then return "nic" end
	return top.name .. " " .. Core.formatAmount(top.gen) .. "/s"
end

-------------------------------------------------- ESP
local ESP = { objs = {} }
local FONT, FONT_BOLD

function ESP.clear()
	for _, o in ipairs(ESP.objs) do pcall(function() o:Destroy() end) end
	ESP.objs = {}
end

function ESP.show(items)
	ESP.clear()
	if not Gui.espFolder then return end
	for i, it in ipairs(items) do
		if i > CONFIG.ESP_MAX then break end
		local adornee = it.overhead and Core.safeGet(it.overhead, "Adornee") or nil
		local anchor = adornee or (it.overhead and it.overhead.Parent) or nil
		local target = it.podium or anchor
		if target then
			pcall(function()
				local h = Instance.new("Highlight")
				h.Adornee = target
				h.FillColor = Color3.fromRGB(255, 196, 0)
				h.FillTransparency = 0.55
				h.OutlineColor = Color3.fromRGB(255, 255, 255)
				h.OutlineTransparency = 0
				h.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
				h.Parent = Gui.espFolder
				table.insert(ESP.objs, h)
			end)
		end
		if anchor then
			pcall(function()
				local b = Instance.new("BillboardGui")
				b.Adornee = anchor
				b.Size = UDim2.new(0, 220, 0, 46)
				b.StudsOffset = Vector3.new(0, 7, 0)
				b.AlwaysOnTop = true
				b.Parent = Gui.espFolder
				local t = Instance.new("TextLabel")
				t.Size = UDim2.new(1, 0, 1, 0)
				t.BackgroundTransparency = 1
				t.Text = tostring(it.name) .. "\n" .. Core.formatAmount(it.gen) .. "/s" .. (it.mutation and ("  " .. it.mutation) or "")
				t.TextColor3 = Color3.fromRGB(255, 220, 60)
				t.TextStrokeTransparency = 0.2
				t.TextScaled = true
				t.Font = FONT_BOLD
				t.Parent = b
				table.insert(ESP.objs, b)
			end)
		end
	end
end

-------------------------------------------------- Discord webhook
local Webhook = { last = 0 }

function Webhook.send(title, items, color)
	if Settings.webhookUrl == "" or #items == 0 then return false end
	local wait = CONFIG.WEBHOOK_INTERVAL - (os.clock() - Webhook.last)
	if wait > 0 then task.wait(wait) end
	Webhook.last = os.clock()
	local lines = {}
	for i, it in ipairs(items) do
		if i > 8 then break end
		table.insert(lines, string.format("**%s** - %s/s%s", tostring(it.name), Core.formatAmount(it.gen), it.mutation and (" - " .. it.mutation) or ""))
	end
	local body = jencode({
		username = "WexHub Finder",
		embeds = { {
			title = title,
			description = table.concat(lines, "\n"),
			color = color or 49407,
			fields = {
				{ name = "Hráči", value = string.format("%d/%d", #Players:GetPlayers(), math.floor(tonumber(Players.MaxPlayers) or 0)), inline = true },
				{ name = "Job ID", value = "`" .. game.JobId .. "`", inline = false },
				{ name = "Připojit", value = "[Otevřít server](" .. Core.joinLink(game.PlaceId, game.JobId) .. ")", inline = false },
			},
		} },
	})
	local _, status = http({ Url = Settings.webhookUrl, Method = "POST", Headers = { ["Content-Type"] = "application/json" }, Body = body })
	if status ~= 200 and status ~= 204 then
		log("Webhook HTTP " .. tostring(status))
		return false
	end
	return true
end

-------------------------------------------------- feed + relay + joiner
local Feed = { items = {}, dead = {} }
local Relay = { seq = 0, ws = nil, mode = "off", lastPoll = 0, lastWsTry = -1000 }
local Joiner = { busy = false }

function Feed.age(f) return f.ageMs / 1000 + (os.clock() - f.receivedAt) end

function Feed.add(f)
	if Feed.dead[f.jobId] then return end
	f.receivedAt = os.clock()
	for i, e in ipairs(Feed.items) do
		if e.jobId == f.jobId and e.name == f.name then
			Feed.items[i] = f
			Gui.feedDirty = true
			return
		end
	end
	table.insert(Feed.items, 1, f)
	while #Feed.items > CONFIG.FEED_MAX do table.remove(Feed.items) end
	Gui.feedDirty = true
end

function Feed.markDead(jobId)
	if type(jobId) ~= "string" then return end
	jobId = jobId:lower()
	Feed.dead[jobId] = true
	for i = #Feed.items, 1, -1 do
		if Feed.items[i].jobId == jobId then table.remove(Feed.items, i) end
	end
	Gui.feedDirty = true
end

function Feed.prune()
	for i = #Feed.items, 1, -1 do
		if Feed.age(Feed.items[i]) > CONFIG.FEED_MAX_AGE then
			table.remove(Feed.items, i)
			Gui.feedDirty = true
		end
	end
end

function Relay.configured() return Settings.relayUrl ~= "" and Settings.relayToken ~= "" end
function Relay.base() return (Settings.relayUrl:gsub("/+$", "")) end
function Relay.headers() return { ["Content-Type"] = "application/json", ["X-Token"] = Settings.relayToken } end

function Relay.report(items)
	if not Relay.configured() then return false end
	local body = jencode({
		placeId = Core.fmtId(game.PlaceId), jobId = game.JobId,
		players = #Players:GetPlayers(), maxPlayers = math.floor(tonumber(Players.MaxPlayers) or 0),
		items = items, v = Core.VERSION,
	})
	local resp, status = http({ Url = Relay.base() .. "/report", Method = "POST", Headers = Relay.headers(), Body = body })
	if status ~= 200 then
		log("Relay /report HTTP " .. tostring(status) .. " " .. tostring(resp or ""):sub(1, 80))
		return false
	end
	return true
end

function Relay.dead(jobId)
	if not Relay.configured() then return end
	http({ Url = Relay.base() .. "/dead", Method = "POST", Headers = Relay.headers(), Body = jencode({ jobId = jobId }) })
end

function Relay.handle(list)
	if type(list) ~= "table" then return end
	for _, raw in ipairs(list) do
		local f = Core.normalizeFinding(raw)
		if f then Feed.add(f) end
	end
end

function Relay.onMessage(msg)
	local d = jdecode(msg)
	if type(d) ~= "table" then return end
	if d.type == "finding" then
		Relay.handle({ d.data })
	elseif d.type == "dead" then
		Feed.markDead(d.jobId)
	elseif d.type == "hello" then
		Relay.seq = tonumber(d.seq) or Relay.seq
	end
end

function Relay.connectWS()
	if not WS_CONNECT then return false end
	local url = Relay.base():gsub("^http", "ws") .. "/ws?token=" .. urlEncode(Settings.relayToken)
	local ok, ws = pcall(WS_CONNECT, url)
	if not ok or type(ws) ~= "table" and type(ws) ~= "userdata" then
		log("WebSocket nejde, jedu přes polling (" .. tostring(ws) .. ")")
		return false
	end
	Relay.ws = ws
	Relay.mode = "ws"
	pcall(function()
		ws.OnMessage:Connect(function(m) Relay.onMessage(m) end)
		ws.OnClose:Connect(function()
			if Relay.ws == ws then
				Relay.ws = nil
				Relay.mode = "poll"
				log("WebSocket zavřen, přepínám na polling")
			end
		end)
	end)
	log("Relay WebSocket připojen")
	return true
end

function Relay.poll()
	local url = Relay.base() .. "/feed?since=" .. math.floor(Relay.seq) .. "&token=" .. urlEncode(Settings.relayToken)
	local body, status = http({ Url = url, Method = "GET", Headers = { ["X-Token"] = Settings.relayToken } })
	if status ~= 200 then return false, status end
	local d = jdecode(body)
	if type(d) ~= "table" then return false, "json" end
	Relay.handle(d.findings)
	if type(d.dead) == "table" then
		for _, j in ipairs(d.dead) do Feed.markDead(j) end
	end
	Relay.seq = tonumber(d.seq) or Relay.seq
	return true
end

function Relay.disconnect()
	if Relay.ws then
		local ws = Relay.ws
		Relay.ws = nil
		pcall(function() ws:Close() end)
	end
	Relay.mode = "off"
end

function Relay.service()
	if not Relay.configured() then
		Runtime.relayState = "relay není nastavený (Nastavení)"
		return
	end
	if Relay.mode ~= "ws" and WS_CONNECT and os.clock() - Relay.lastWsTry >= CONFIG.WS_RETRY then
		Relay.lastWsTry = os.clock()
		if Relay.connectWS() then
			Runtime.relayState = "WebSocket"
			return
		end
	end
	if Relay.mode == "ws" then
		Runtime.relayState = "WebSocket"
		return
	end
	Relay.mode = "poll"
	if os.clock() - Relay.lastPoll >= CONFIG.POLL_INTERVAL then
		Relay.lastPoll = os.clock()
		local ok, st = Relay.poll()
		Runtime.relayState = ok and "polling OK" or ("polling chyba " .. tostring(st))
	end
end

function Joiner.eligible(f)
	if Feed.dead[f.jobId] or State.tried[f.jobId] then return false end
	if f.jobId == game.JobId:lower() then return false end
	if Feed.age(f) > (tonumber(Settings.joinMaxAge) or 45) then return false end
	if f.maxPlayers > 0 and f.players >= f.maxPlayers then return false end
	return Core.matchFilter(f, Filter) and Core.serverOk(f.players, Filter)
end

function Joiner.join(f, manual)
	if Joiner.busy then return end
	Joiner.busy = true
	State.tried[f.jobId] = os.time()
	local hasTarget = (f.name ~= nil and f.name ~= "") or (tonumber(f.gen) or 0) > 0
	-- A bare Job ID join has nothing to verify after arrival.
	State.joinTarget = hasTarget and { jobId = f.jobId, name = f.name or "", gen = f.gen or 0 } or { jobId = "", name = "", gen = 0 }
	Runtime.sub = "join"
	log(string.format("Připojuji: %s %s/s (%d/%d)", tostring(f.name), Core.formatAmount(f.gen), math.floor(f.players or 0), math.floor(f.maxPlayers or 0)))
	local _, kind, msg = TP.go(f.jobId)
	Joiner.busy = false
	if kind == "stopped" then return end
	State.joinTarget = { jobId = "", name = "", gen = 0 }
	saveState()
	if kind == "full" or kind == "gone" then Feed.markDead(f.jobId) end
	if kind == "gone" then Relay.dead(f.jobId) end
	handleTeleportFailure(kind, msg, { id = f.jobId })
	if manual then refresh() end
end

function Joiner.consider()
	if Runtime.mode ~= "joiner" or Runtime.paused or Runtime.verifying or Joiner.busy or not Settings.autoJoin then return end
	local best
	for _, f in ipairs(Feed.items) do
		if Joiner.eligible(f) and (not best or f.gen > best.gen) then best = f end
	end
	if best then Joiner.join(best) end
end

-------------------------------------------------- found / arrival flows
local function onFound(items, source)
	Runtime.found = { items = items, jobId = game.JobId, at = os.time() }
	State.stats.found = State.stats.found + 1
	if Settings.espOnFound then ESP.show(items) end
	local top = items[1]
	log(string.format("NALEZENO (%s): %s %s/s%s, majitel %s", source, tostring(top.name), Core.formatAmount(top.gen),
		top.mutation and (" " .. top.mutation) or "", tostring(top.owner or "?")))
	notify("Nalezeno!", tostring(top.name) .. " " .. Core.formatAmount(top.gen) .. "/s")
	task.spawn(function() Webhook.send("Nalezeno: " .. tostring(top.name), items, 16766720) end)
end

local function finderArrival()
	Runtime.sub = "scan"
	local r = scanSettled()
	State.stats.scanned = State.stats.scanned + 1
	saveState()
	if not r then return false end
	log(string.format("Server: %d brainrotů v %d bázích, top %s", #r.items, r.plotsOwned, describeTop(r)))
	if not r.hasPlots then log("Složka '" .. GAME.PATHS.PLOTS .. "' nenalezena: udělej Diagnostický dump (Info).") end
	local matches = Core.findMatches(r.items, Filter)
	if #matches > 0 then
		onFound(matches, "finder")
		setMode("idle")
		Runtime.sub = "found"
		return true
	end
	return false
end

local function scannerArrival()
	Runtime.sub = "scan"
	local r = scanSettled()
	State.stats.scanned = State.stats.scanned + 1
	if not r then saveState() return end
	local minReport = Core.parseAmount(Settings.reportMin) or 0
	local minHook = Core.parseAmount(Settings.webhookMin) or 0
	local out, hook = {}, {}
	for _, it in ipairs(r.items) do
		if it.gen >= minReport and #out < CONFIG.REPORT_MAX_ITEMS then
			table.insert(out, { name = it.name, gen = it.gen, genText = it.genText, mutation = it.mutation, rarity = it.rarity })
		end
		if it.gen >= minHook and #hook < 8 then table.insert(hook, it) end
	end
	log(string.format("Sken: %d brainrotů, top %s, k nahlášení %d", #r.items, describeTop(r), #out))
	if #out > 0 and Relay.configured() then
		if Relay.report(out) then State.stats.reported = State.stats.reported + #out end
	end
	if #hook > 0 then Webhook.send("Scanner: " .. tostring(hook[1].name), hook, 49407) end
	saveState()
end

local function joinerArrival()
	local t = State.joinTarget
	if type(t) ~= "table" or type(t.jobId) ~= "string" or t.jobId == "" or t.jobId:lower() ~= game.JobId:lower() then return end
	State.joinTarget = { jobId = "", name = "", gen = 0 }
	saveState()
	Runtime.sub = "scan"
	Runtime.verifying = true -- no auto join elsewhere until this server is checked
	local r = scanSettled()
	Runtime.verifying = false
	local hit
	if r then
		local want = (t.name or ""):lower()
		for _, it in ipairs(r.items) do
			local same = (want ~= "" and want ~= "?" and it.name:lower() == want)
				or ((want == "" or want == "?") and t.gen > 0 and math.abs(it.gen - t.gen) <= t.gen * 0.02)
			if same then hit = it break end
		end
	end
	if hit then
		onFound({ hit }, "joiner")
		if Runtime.mode == "joiner" then Runtime.paused = true end
		Runtime.sub = "found"
	else
		log("Cíl " .. tostring(t.name) .. " tu už není (ukraden / odešel).")
		Relay.dead(game.JobId)
		Feed.markDead(game.JobId)
		Runtime.sub = (Runtime.mode == "joiner") and "listen" or "idle"
	end
	if refresh then refresh() end
end

local function arrivalCheck()
	local job = game.JobId:lower()
	State.visited[job] = os.time()
	if type(State.pending) == "string" and State.pending ~= "" and State.pending:lower() == job then
		State.stats.hops = State.stats.hops + 1
		log("Skok OK -> " .. job:sub(1, 8))
	end
	State.pending = ""
	saveState()
	if type(State.joinTarget) == "table" and State.joinTarget.jobId ~= "" then
		task.spawn(joinerArrival)
	end
end

-------------------------------------------------- diagnostics
local Diag = {}

function Diag.caps()
	return string.format("request %s | soubory %s | queue_on_teleport %s | WebSocket %s | schránka %s | gethui %s",
		yn(REQUEST), yn(Store.ok()), yn(QUEUE), yn(WS_CONNECT), yn(CLIP), yn(HUI))
end

function Diag.dump()
	local out = {}
	local function w(s) table.insert(out, s) end
	local function textOf(inst)
		if isA(inst, "TextLabel") or isA(inst, "TextButton") or isA(inst, "TextBox") then
			return ' "' .. Core.stripRich(Core.safeGet(inst, "Text")):sub(1, 60) .. '"'
		end
		return ""
	end
	local lines = 0
	local function tree(inst, depth, maxDepth, perLevel)
		if lines > 700 then return end
		lines = lines + 1
		w(string.rep("  ", depth) .. inst.Name .. " [" .. inst.ClassName .. "]" .. textOf(inst))
		if depth >= maxDepth then return end
		local kids = inst:GetChildren()
		for i, c in ipairs(kids) do
			if i > perLevel then
				w(string.rep("  ", depth + 1) .. "... +" .. (#kids - perLevel) .. " dalších")
				break
			end
			tree(c, depth + 1, maxDepth, perLevel)
		end
	end
	w("WexHub Finder " .. Core.VERSION .. " dump " .. os.date("%Y-%m-%d %H:%M:%S"))
	w("Executor: " .. execName() .. " | " .. Diag.caps())
	w("PlaceId " .. Core.fmtId(game.PlaceId) .. " (čekám " .. Core.fmtId(GAME.PLACE_ID) .. ") JobId " .. game.JobId)
	w("Hráči " .. #Players:GetPlayers() .. "/" .. tostring(Players.MaxPlayers) .. " | StreamingEnabled " .. tostring(Core.safeGet(workspace, "StreamingEnabled")))
	w("Auto pokračování po skoku: " .. yn(canAutoContinue()))
	w("")
	w("== workspace děti ==")
	for i, c in ipairs(workspace:GetChildren()) do
		if i > 120 then w("  ...") break end
		w("  " .. c.Name .. " [" .. c.ClassName .. "] dětí " .. #c:GetChildren())
	end
	local plots = workspace:FindFirstChild(GAME.PATHS.PLOTS)
	w("")
	if plots then
		w("== " .. GAME.PATHS.PLOTS .. ": " .. #plots:GetChildren() .. " bází ==")
		local sample
		for _, p in ipairs(plots:GetChildren()) do
			local pods = p:FindFirstChild(GAME.PATHS.PODIUMS)
			if pods and #pods:GetChildren() > 0 then sample = p break end
		end
		sample = sample or plots:GetChildren()[1]
		if sample then
			w("-- vzorová báze: " .. sample:GetFullName())
			tree(sample, 0, 7, 6)
		end
	else
		w("== složka " .. GAME.PATHS.PLOTS .. " NENALEZENA ==")
	end
	w("")
	w("== BillboardGui s textem '$x/s' (celý workspace, max 40) ==")
	local count, visitedN = 0, 0
	for _, d in ipairs(workspace:GetDescendants()) do
		visitedN = visitedN + 1
		if visitedN > 400000 or count >= 40 then break end
		if isA(d, "BillboardGui") and Core.hasRateLabel(d) then
			count = count + 1
			local ad = Core.safeGet(d, "Adornee")
			w(d:GetFullName() .. "  adornee=" .. (ad and ad:GetFullName() or "nil"))
			for _, l in ipairs(d:GetDescendants()) do
				if isA(l, "TextLabel") then
					w("    " .. l.Name .. " = \"" .. Core.stripRich(Core.safeGet(l, "Text")):sub(1, 60) .. "\" visible=" .. tostring(Core.safeGet(l, "Visible")))
				end
			end
		end
	end
	w("nalezeno " .. count)
	local r = scanNow()
	w("")
	if r then
		w(string.format("== sken: báze %d (obsazené %d), overheady %d, brainroty %d (known %d, generic %d), nečitelné %d, ignorované %d, moje %d, pás %d ==",
			r.plots, r.plotsOwned, r.overheads, #r.items, r.known, r.generic, r.unparsed, r.ignored, r.skippedOwn, r.skippedConveyor))
		for i, it in ipairs(r.items) do
			if i > 25 then break end
			w(string.format("  %s | %s/s (%s) | %s | %s | majitel %s | %s", tostring(it.name), Core.formatAmount(it.gen), tostring(it.genText),
				tostring(it.rarity), tostring(it.mutation), tostring(it.owner), it.strategy))
		end
	end
	local text = table.concat(out, "\n")
	local fname = "dump_" .. os.time() .. ".txt"
	local saved = Store.writeText(fname, text)
	local copied = clip(text)
	log("Dump: " .. (saved and ("uloženo " .. CONFIG.DATA_DIR .. "/" .. fname) or "neuloženo") .. (copied and ", zkopírováno" or ""))
	return text
end

-------------------------------------------------- GUI
local function enumFont(name, fallback)
	local ok, f = pcall(function() return Enum.Font[name] end)
	if ok and f then return f end
	return Enum.Font[fallback]
end
FONT = enumFont("BuilderSans", "Gotham")
FONT_BOLD = enumFont("BuilderSansBold", "GothamBold")

local C = {
	bg = Color3.fromRGB(16, 18, 26), panel = Color3.fromRGB(27, 30, 41), panel2 = Color3.fromRGB(39, 43, 58),
	accent = Color3.fromRGB(0, 190, 255), good = Color3.fromRGB(40, 180, 100), bad = Color3.fromRGB(215, 70, 60),
	warn = Color3.fromRGB(235, 185, 20), text = Color3.fromRGB(236, 239, 246), dim = Color3.fromRGB(150, 157, 175),
}

local function new(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props or {}) do o[k] = v end
	if parent then o.Parent = parent end
	return o
end
local function corner(o, r) return new("UICorner", { CornerRadius = UDim.new(0, r or 6) }, o) end

local function guiParent()
	if HUI then
		local ok, h = pcall(HUI)
		if ok and h then return h end
	end
	local ok, cg = pcall(function() return game:GetService("CoreGui") end)
	if ok and cg then
		local writable = pcall(function()
			local f = Instance.new("Folder")
			f.Parent = cg
			f:Destroy()
		end)
		if writable then return cg end
	end
	return LP:WaitForChild("PlayerGui")
end

local function makeDraggable(handle, target)
	local dragging, startInput, startPos = false, nil, nil
	connect(handle.InputBegan, function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging, startInput, startPos = true, input.Position, target.Position
			local c
			c = input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then
					dragging = false
					if c then c:Disconnect() end
				end
			end)
		end
	end)
	connect(UIS.InputChanged, function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			local d = input.Position - startInput
			target.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)
end

local function safeCall(fn, ...)
	local args = { ... }
	local n = select("#", ...)
	task.spawn(function()
		local ok, err = pcall(fn, unpack(args, 1, n))
		if not ok then log("Chyba: " .. tostring(err)) end
	end)
end

local tabs, tabOrder = {}, {}

local function addTab(bar, pages, name)
	local b = new("TextButton", {
		Size = UDim2.new(0.2, -4, 1, 0), BackgroundColor3 = C.panel2, Text = name, TextColor3 = C.dim,
		Font = FONT_BOLD, TextSize = 12, AutoButtonColor = true, LayoutOrder = #tabOrder + 1, BorderSizePixel = 0,
	}, bar)
	corner(b, 6)
	local page = new("ScrollingFrame", {
		Size = UDim2.new(1, 0, 1, 0), BackgroundTransparency = 1, BorderSizePixel = 0, ScrollBarThickness = 4,
		CanvasSize = UDim2.new(0, 0, 0, 0), AutomaticCanvasSize = Enum.AutomaticSize.Y, Visible = false,
	}, pages)
	new("UIListLayout", { Padding = UDim.new(0, 6), SortOrder = Enum.SortOrder.LayoutOrder }, page)
	local t = { btn = b, page = page, n = 0 }
	tabs[name] = t
	table.insert(tabOrder, name)
	connect(b.Activated, function() Gui.select(name) end)
	return t
end

local function nextOrder(tab)
	tab.n = tab.n + 1
	return tab.n
end

local function header(tab, text)
	return new("TextLabel", {
		Size = UDim2.new(1, -6, 0, 20), BackgroundTransparency = 1, Text = text, TextColor3 = C.accent,
		Font = FONT_BOLD, TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = nextOrder(tab),
	}, tab.page)
end

local function button(tab, text, color, cb)
	local b = new("TextButton", {
		Size = UDim2.new(1, -6, 0, 34), BackgroundColor3 = color or C.panel2, Text = text, TextColor3 = C.text,
		Font = FONT_BOLD, TextSize = 14, AutoButtonColor = true, LayoutOrder = nextOrder(tab), BorderSizePixel = 0,
	}, tab.page)
	corner(b, 6)
	connect(b.Activated, function() safeCall(cb, b) end)
	return b
end

local function toggle(tab, text, get, set)
	local b
	local function paint()
		local on = get() == true
		b.Text = text .. ": " .. (on and "ZAP" or "VYP")
		b.BackgroundColor3 = on and C.good or C.panel2
	end
	b = button(tab, text, nil, function()
		set(not get())
		paint()
	end)
	paint()
	return b, paint
end

local function choice(tab, text, options, labels, get, set)
	local b
	local function paint()
		local cur = get()
		for i, o in ipairs(options) do
			if o == cur then b.Text = text .. ": " .. labels[i] return end
		end
		b.Text = text .. ": ?"
	end
	b = button(tab, text, nil, function()
		local cur, idx = get(), 1
		for i, o in ipairs(options) do
			if o == cur then idx = i end
		end
		set(options[idx % #options + 1])
		paint()
	end)
	paint()
	return b
end

local function input(tab, label, get, set, placeholder)
	local row = new("Frame", {
		Size = UDim2.new(1, -6, 0, 34), BackgroundColor3 = C.panel, LayoutOrder = nextOrder(tab), BorderSizePixel = 0,
	}, tab.page)
	corner(row, 6)
	new("TextLabel", {
		Size = UDim2.new(0.45, -8, 1, 0), Position = UDim2.new(0, 8, 0, 0), BackgroundTransparency = 1, Text = label,
		TextColor3 = C.dim, Font = FONT, TextSize = 13, TextXAlignment = Enum.TextXAlignment.Left, TextWrapped = true,
	}, row)
	local box = new("TextBox", {
		Size = UDim2.new(0.55, -6, 1, -8), Position = UDim2.new(0.45, 0, 0, 4), BackgroundColor3 = C.panel2,
		Text = tostring(get() or ""), PlaceholderText = placeholder or "", TextColor3 = C.text, Font = FONT,
		TextSize = 13, ClearTextOnFocus = false, TextXAlignment = Enum.TextXAlignment.Left, BorderSizePixel = 0,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, row)
	corner(box, 4)
	new("UIPadding", { PaddingLeft = UDim.new(0, 6), PaddingRight = UDim.new(0, 6) }, box)
	connect(box.FocusLost, function()
		local ok, norm = set(box.Text)
		box.TextColor3 = (ok == false) and C.bad or C.text
		if norm ~= nil then box.Text = tostring(norm) else box.Text = tostring(get() or "") end
	end)
	return box
end

local function textBlock(tab, height)
	local l = new("TextLabel", {
		Size = UDim2.new(1, -6, 0, height or 40), BackgroundColor3 = C.panel, Text = "", TextColor3 = C.text,
		Font = FONT, TextSize = 12, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = nextOrder(tab), BorderSizePixel = 0,
	}, tab.page)
	corner(l, 6)
	new("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8), PaddingTop = UDim.new(0, 6) }, l)
	return l
end

local function listBox(tab)
	local f = new("Frame", {
		Size = UDim2.new(1, -6, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
		LayoutOrder = nextOrder(tab),
	}, tab.page)
	new("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, f)
	return f
end

local function clearList(f)
	for _, c in ipairs(f:GetChildren()) do
		if not c:IsA("UIListLayout") then c:Destroy() end
	end
end

local function listRow(f, order, text, btnText, color, cb)
	local row = new("Frame", {
		Size = UDim2.new(1, 0, 0, 32), BackgroundColor3 = C.panel, LayoutOrder = order, BorderSizePixel = 0,
	}, f)
	corner(row, 6)
	local w = btnText and -70 or -10
	new("TextLabel", {
		Size = UDim2.new(1, w, 1, 0), Position = UDim2.new(0, 8, 0, 0), BackgroundTransparency = 1, Text = text,
		TextColor3 = color or C.text, Font = FONT, TextSize = 12, TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, row)
	if btnText then
		local b = new("TextButton", {
			Size = UDim2.new(0, 58, 1, -6), Position = UDim2.new(1, -62, 0, 3), BackgroundColor3 = C.accent,
			Text = btnText, TextColor3 = Color3.fromRGB(10, 12, 18), Font = FONT_BOLD, TextSize = 12, BorderSizePixel = 0,
		}, row)
		corner(b, 5)
		connect(b.Activated, function() safeCall(cb) end)
	end
	return row
end

local MODE_NAMES = { idle = "NEČINNÝ", finder = "FINDER", scanner = "SCANNER (bot)", joiner = "JOINER" }
local SUB_NAMES = {
	idle = "", start = "startuji", scan = "skenuji server", hop = "skáču na další server",
	found = "NALEZENO", blocked = "teleport blokován", listen = "čekám na nálezy", join = "připojuji se",
}

function Gui.select(name)
	for n, t in pairs(tabs) do
		local on = n == name
		t.page.Visible = on
		t.btn.BackgroundColor3 = on and C.accent or C.panel2
		t.btn.TextColor3 = on and Color3.fromRGB(10, 12, 18) or C.dim
	end
end

local function amountSetter(get, setv)
	return function(text)
		local t = Core.trim(text)
		if t == "" then setv("") saveSettings() return true, "" end
		local v = Core.parseAmount(t)
		if not v then return false, nil end
		setv(t:upper())
		saveSettings()
		return true, t:upper()
	end
end

local function intSetter(lo, hi, setv)
	return function(text)
		local v = tonumber(Core.trim(text))
		if not v then return false, nil end
		v = clamp(math.floor(v), lo, hi)
		setv(v)
		saveSettings()
		return true, v
	end
end

local function numSetter(lo, hi, setv)
	return function(text)
		local v = tonumber(Core.trim(text))
		if not v then return false, nil end
		v = clamp(v, lo, hi)
		setv(v)
		saveSettings()
		return true, v
	end
end

local function textSetter(setv, validate)
	return function(text)
		local t = Core.trim(text)
		if validate and t ~= "" and not validate(t) then return false, nil end
		setv(t)
		saveSettings()
		return true, t
	end
end

function Gui.build()
	local root = guiParent()
	local sg = new("ScreenGui", { Name = "WexHubFinder", ResetOnSpawn = false, ZIndexBehavior = Enum.ZIndexBehavior.Sibling, DisplayOrder = 999 })
	if type(syn) == "table" and type(syn.protect_gui) == "function" then pcall(syn.protect_gui, sg) end
	sg.Parent = root
	Gui.sg = sg
	Gui.espFolder = new("Folder", { Name = "WexHubFinderESP" }, root)

	local main = new("Frame", {
		Name = "Main", Size = UDim2.new(0, 340, 0, 440), Position = UDim2.new(0, 16, 0.5, -220),
		BackgroundColor3 = C.bg, BorderSizePixel = 0, Active = true,
	}, sg)
	corner(main, 10)
	new("UIStroke", { Color = C.accent, Thickness = 1, Transparency = 0.55 }, main)
	local scale = new("UIScale", {}, main)
	local cam = workspace.CurrentCamera
	if cam then
		local vp = cam.ViewportSize
		scale.Scale = clamp(math.min(1, vp.X / 380, vp.Y / 500), 0.6, 1)
	end
	Gui.main = main

	local title = new("Frame", { Size = UDim2.new(1, 0, 0, 34), BackgroundColor3 = C.panel, BorderSizePixel = 0, Active = true }, main)
	corner(title, 10)
	new("TextLabel", {
		Size = UDim2.new(1, -90, 1, 0), Position = UDim2.new(0, 12, 0, 0), BackgroundTransparency = 1,
		Text = "WexHub - Finder v" .. Core.VERSION, TextColor3 = C.text, Font = FONT_BOLD, TextSize = 15,
		TextXAlignment = Enum.TextXAlignment.Left,
	}, title)
	local function titleBtn(text, x, cb)
		local b = new("TextButton", {
			Size = UDim2.new(0, 30, 0, 26), Position = UDim2.new(1, x, 0, 4), BackgroundColor3 = C.panel2,
			Text = text, TextColor3 = C.text, Font = FONT_BOLD, TextSize = 16, BorderSizePixel = 0,
		}, title)
		corner(b, 6)
		connect(b.Activated, cb)
		return b
	end
	makeDraggable(title, main)

	local mini = new("TextButton", {
		Size = UDim2.new(0, 52, 0, 52), Position = UDim2.new(0, 16, 0.5, -26), BackgroundColor3 = C.panel,
		Text = "WX", TextColor3 = C.accent, Font = FONT_BOLD, TextSize = 18, Visible = false, BorderSizePixel = 0, Active = true,
	}, sg)
	corner(mini, 26)
	new("UIStroke", { Color = C.accent, Thickness = 2, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, mini)
	makeDraggable(mini, mini)
	Gui.mini = mini
	connect(mini.Activated, function()
		mini.Visible = false
		main.Visible = true
	end)
	titleBtn("-", -70, function()
		main.Visible = false
		mini.Visible = true
	end)
	titleBtn("x", -36, function()
		mini.Visible = false
		main.Visible = false
		log("GUI skryto. Spusť skript znovu pro zobrazení, nebo Info -> Ukončit.")
	end)

	Gui.status = new("TextLabel", {
		Size = UDim2.new(1, -16, 0, 46), Position = UDim2.new(0, 8, 0, 40), BackgroundColor3 = C.panel, Text = "",
		TextColor3 = C.text, Font = FONT, TextSize = 12, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left,
		TextYAlignment = Enum.TextYAlignment.Top, BorderSizePixel = 0,
	}, main)
	corner(Gui.status, 6)
	new("UIPadding", { PaddingLeft = UDim.new(0, 8), PaddingRight = UDim.new(0, 8), PaddingTop = UDim.new(0, 5) }, Gui.status)

	local bar = new("Frame", { Size = UDim2.new(1, -16, 0, 28), Position = UDim2.new(0, 8, 0, 92), BackgroundTransparency = 1 }, main)
	new("UIListLayout", { FillDirection = Enum.FillDirection.Horizontal, Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, bar)
	local pages = new("Frame", { Size = UDim2.new(1, -16, 1, -132), Position = UDim2.new(0, 8, 0, 126), BackgroundTransparency = 1 }, main)

	------------------------------------------------ Finder tab
	local tF = addTab(bar, pages, "Finder")
	Gui.finderBtn = button(tF, "START FINDER", C.good, function()
		if Runtime.mode == "finder" then
			setMode("idle")
			log("Finder zastaven.")
		else
			ESP.clear()
			Runtime.found = nil
			TP.strikes = 0
			setMode("finder")
			if not canAutoContinue() then
				log("Pozor: po skoku se skript sám nespustí, pokud není v Autoexecute nebo uložený jako " .. CONFIG.SCRIPT_FILE .. " (viz README).")
			end
			log("Finder spuštěn. Filtr: min " .. Core.formatAmount(Filter.minGen) .. "/s")
		end
	end)
	button(tF, "Skenovat tento server", nil, function()
		local r = scanNow()
		if r then log(string.format("Sken: %d brainrotů, top %s", #r.items, describeTop(r))) end
	end)
	button(tF, "ESP na shody s filtrem", nil, function()
		local r = Runtime.lastScan or scanNow()
		if not r then return end
		local m = Core.findMatches(r.items, Filter)
		if #m == 0 then
			log("Žádná shoda s filtrem, ukazuji top 5.")
			m = {}
			for i = 1, math.min(5, #r.items) do m[i] = r.items[i] end
		end
		ESP.show(m)
	end)
	button(tF, "Vypnout ESP", nil, function() ESP.clear() end)
	button(tF, "Kopírovat odkaz na tento server", nil, function()
		local ok = clip(Core.joinLink(game.PlaceId, game.JobId))
		log(ok and "Odkaz zkopírován." or ("Schránka nejde. Job ID: " .. game.JobId))
	end)
	header(tF, "Výsledky posledního skenu")
	Gui.resultsInfo = textBlock(tF, 34)
	Gui.resultsList = listBox(tF)

	------------------------------------------------ Joiner tab
	local tJ = addTab(bar, pages, "Joiner")
	Gui.joinerBtn = button(tJ, "START JOINER", C.good, function()
		if Runtime.mode == "joiner" then
			setMode("idle")
			Relay.disconnect()
			log("Joiner zastaven.")
		else
			if not Relay.configured() then log("Nejdřív nastav Relay URL a token (Nastavení).") return end
			TP.strikes = 0
			setMode("joiner")
			log("Joiner spuštěn.")
		end
	end)
	toggle(tJ, "Auto join", function() return Settings.autoJoin end, function(v) Settings.autoJoin = v saveSettings() end)
	button(tJ, "Pokračovat v auto join (po nálezu)", nil, function()
		Runtime.paused = false
		ESP.clear()
		log("Auto join pokračuje.")
	end)
	Gui.relayInfo = textBlock(tJ, 34)
	header(tJ, "Živý feed nálezů")
	Gui.feedList = listBox(tJ)
	header(tJ, "Ruční připojení")
	local manualJob = ""
	input(tJ, "Job ID", function() return manualJob end, function(t)
		t = Core.trim(t):lower()
		if t ~= "" and not Core.isGuid(t) then return false, nil end
		manualJob = t
		return true, t
	end, "xxxxxxxx-xxxx-...")
	button(tJ, "Připojit na Job ID", nil, function()
		if not Core.isGuid(manualJob) then log("Neplatné Job ID.") return end
		Joiner.join({ jobId = manualJob, name = "", gen = 0, players = 0, maxPlayers = 0 }, true)
	end)
	header(tJ, "Scanner bot (alt účty)")
	Gui.scannerBtn = button(tJ, "START SCANNER", C.warn, function()
		if Runtime.mode == "scanner" then
			setMode("idle")
			log("Scanner zastaven.")
		else
			if not Relay.configured() and Settings.webhookUrl == "" then
				log("Scanner potřebuje relay nebo Discord webhook (Nastavení).")
				return
			end
			TP.strikes = 0
			setMode("scanner")
			log("Scanner spuštěn: hlásí vše od " .. Core.formatAmount(Core.parseAmount(Settings.reportMin) or 0) .. "/s.")
		end
	end)

	------------------------------------------------ Filter tab
	local tL = addTab(bar, pages, "Filtry")
	local F = Settings.filter
	header(tL, "Brainrot")
	input(tL, "Min za sekundu", function() return F.minGen end, amountSetter(nil, function(v) F.minGen = v end), "např. 10M")
	input(tL, "Max za sekundu", function() return F.maxGen end, amountSetter(nil, function(v) F.maxGen = v end), "prázdné = bez limitu")
	input(tL, "Jméno obsahuje", function() return F.include end, textSetter(function(v) F.include = v end), "čárkou: garama, la grande")
	input(tL, "Vynechat jména", function() return F.exclude end, textSetter(function(v) F.exclude = v end), "čárkou")
	input(tL, "Mutace", function() return F.mutations end, textSetter(function(v) F.mutations = v end), "čárkou, prázdné = jakákoli")
	input(tL, "Rarita", function() return F.rarities end, textSetter(function(v) F.rarities = v end), "např. secret, god")
	toggle(tL, "Vynechat neznámá jména", function() return F.ignoreUnknown end, function(v) F.ignoreUnknown = v saveSettings() end)
	header(tL, "Server")
	input(tL, "Min hráčů", function() return F.minPlayers end, intSetter(0, 100, function(v) F.minPlayers = v end))
	input(tL, "Max hráčů", function() return F.maxPlayers end, intSetter(0, 100, function(v) F.maxPlayers = v end))
	toggle(tL, "Počítat i moji bázi", function() return Settings.includeOwn end, function(v) Settings.includeOwn = v saveSettings() end)
	toggle(tL, "Počítat i pás v obchodě", function() return Settings.includeConveyor end, function(v) Settings.includeConveyor = v saveSettings() end)

	------------------------------------------------ Settings tab
	local tS = addTab(bar, pages, "Nastav.")
	header(tS, "Relay server (profi režim)")
	input(tS, "Relay URL", function() return Settings.relayUrl end, textSetter(function(v) Settings.relayUrl = v end,
		function(t) return t:match("^https?://[%w%.%-:]+") ~= nil end), "https://tvuj-relay...")
	input(tS, "Relay token", function() return Settings.relayToken end, textSetter(function(v) Settings.relayToken = v end), "stejný jako TOKEN na serveru")
	button(tS, "Test relay", nil, function()
		if Settings.relayUrl == "" then log("Relay URL je prázdná.") return end
		local body, status = http({ Url = Relay.base() .. "/health", Method = "GET" })
		log("Relay /health: HTTP " .. tostring(status) .. " " .. tostring(body or ""):sub(1, 120))
	end)
	header(tS, "Discord webhook (volitelné)")
	input(tS, "Webhook URL", function() return Settings.webhookUrl end, textSetter(function(v) Settings.webhookUrl = v end,
		function(t) return t:match("^https://[%w%.%-]*discord[%w%.%-]*%.com/api/webhooks/") ~= nil end), "https://discord.com/api/webhooks/...")
	input(tS, "Webhook od", function() return Settings.webhookMin end, amountSetter(nil, function(v) Settings.webhookMin = v end), "např. 10M")
	button(tS, "Test webhook", nil, function()
		local ok = Webhook.send("Test WexHub Finder", { { name = "Test", gen = 1e6 } }, 49407)
		log(ok and "Webhook OK." or "Webhook selhal (URL?).")
	end)
	header(tS, "Hopping a scanner")
	choice(tS, "Pořadí serverů", { "most", "least", "random" }, { "nejplnější", "nejprázdnější", "náhodně" },
		function() return Settings.order end, function(v) Settings.order = v Pool.pages = CONFIG.SERVER_PAGES saveSettings() end)
	input(tS, "Pauza mezi skoky (s)", function() return Settings.hopDelay end, numSetter(0.2, 30, function(v) Settings.hopDelay = v end))
	input(tS, "Scanner hlásí od", function() return Settings.reportMin end, amountSetter(nil, function(v) Settings.reportMin = v end), "např. 1M")
	input(tS, "Max stáří nálezu (s)", function() return Settings.joinMaxAge end, intSetter(5, 600, function(v) Settings.joinMaxAge = v end))
	toggle(tS, "ESP při nálezu", function() return Settings.espOnFound end, function(v) Settings.espOnFound = v saveSettings() end)
	toggle(tS, "Notifikace", function() return Settings.notify end, function(v) Settings.notify = v saveSettings() end)

	------------------------------------------------ Info tab
	local tI = addTab(bar, pages, "Info")
	Gui.infoBlock = textBlock(tI, 96)
	button(tI, "Diagnostický dump", C.accent, function() Diag.dump() end)
	button(tI, "Kopírovat log", nil, function()
		local ok = clip(table.concat(Log.lines, "\n"))
		log(ok and "Log zkopírován." or "Schránka nejde.")
	end)
	button(tI, "Vymazat navštívené servery", nil, function()
		State.visited = {}
		State.tried = {}
		saveState()
		log("Seznam navštívených serverů vymazán.")
	end)
	button(tI, "Ukončit skript", C.bad, function() ENV.__WEXFINDER_RUNNING.stop() end)
	header(tI, "Log")
	Gui.logBlock = textBlock(tI, 230)

	Gui.select("Finder")
end

function Gui.renderResults()
	if not Gui.resultsList then return end
	Gui.resultsDirty = false
	clearList(Gui.resultsList)
	local r = Runtime.lastScan
	if not r then
		Gui.resultsInfo.Text = "Zatím žádný sken."
		return
	end
	Gui.resultsInfo.Text = string.format("Báze %d (obsazené %d) | overheady %d | brainroty %d | nečitelné %d | moje %d | pás %d",
		r.plots, r.plotsOwned, r.overheads, #r.items, r.unparsed, r.skippedOwn, r.skippedConveyor)
	for i, it in ipairs(r.items) do
		if i > 15 then break end
		local match = Core.matchFilter(it, Filter)
		local text = string.format("%s%s | %s/s%s | %s", match and "* " or "", tostring(it.name), Core.formatAmount(it.gen),
			it.mutation and (" | " .. it.mutation) or "", tostring(it.owner or "?"))
		listRow(Gui.resultsList, i, text, "ESP", match and C.warn or C.text, function() ESP.show({ it }) end)
	end
end

function Gui.renderFeed()
	if not Gui.feedList then return end
	Gui.feedDirty = false
	clearList(Gui.feedList)
	if #Feed.items == 0 then
		listRow(Gui.feedList, 1, Relay.configured() and "Zatím nic. Feed jede jen v režimu JOINER." or "Relay není nastavený.", nil, C.dim)
		return
	end
	for i, f in ipairs(Feed.items) do
		if i > 15 then break end
		local ok = Core.matchFilter(f, Filter)
		local text = string.format("%s%s | %s/s | %d/%d | %ds", ok and "* " or "", f.name, Core.formatAmount(f.gen),
			math.floor(f.players), math.floor(f.maxPlayers), math.floor(Feed.age(f)))
		listRow(Gui.feedList, i, text, "JOIN", ok and C.warn or C.text, function() Joiner.join(f, true) end)
	end
end

refresh = function()
	if not Gui.status then return end
	local sub = SUB_NAMES[Runtime.sub] or Runtime.sub
	local last = Log.lines[#Log.lines] or ""
	Gui.status.Text = (MODE_NAMES[Runtime.mode] or Runtime.mode) .. (sub ~= "" and (" - " .. sub) or "")
		.. (Runtime.paused and " (pauza)" or "") .. "\n" .. last
	Gui.status.TextColor3 = (Runtime.sub == "found") and C.warn or ((Runtime.sub == "blocked") and C.bad or C.text)
	Gui.finderBtn.Text = (Runtime.mode == "finder") and "STOP FINDER" or "START FINDER"
	Gui.finderBtn.BackgroundColor3 = (Runtime.mode == "finder") and C.bad or C.good
	Gui.joinerBtn.Text = (Runtime.mode == "joiner") and "STOP JOINER" or "START JOINER"
	Gui.joinerBtn.BackgroundColor3 = (Runtime.mode == "joiner") and C.bad or C.good
	Gui.scannerBtn.Text = (Runtime.mode == "scanner") and "STOP SCANNER" or "START SCANNER"
	Gui.scannerBtn.BackgroundColor3 = (Runtime.mode == "scanner") and C.bad or C.warn
	Gui.relayInfo.Text = "Relay: " .. tostring(Runtime.relayState) .. " | nálezů ve feedu " .. #Feed.items
		.. (Runtime.paused and " | POZASTAVENO po nálezu" or "")
	local s = State.stats
	Gui.infoBlock.Text = string.format("Executor: %s\n%s\nPlaceId %s %s | StreamingEnabled %s\nAuto pokračování po skoku: %s\nSkeny %d | skoky %d | nálezy %d | nahlášeno %d | navštívené %d",
		execName(), Diag.caps(), Core.fmtId(game.PlaceId), (game.PlaceId == GAME.PLACE_ID) and "(OK)" or "(jiná hra!)",
		tostring(Core.safeGet(workspace, "StreamingEnabled")), yn(canAutoContinue()),
		s.scanned, s.hops, s.found, s.reported, Core.pruneTimes(State.visited, os.time(), CONFIG.VISITED_TTL, CONFIG.VISITED_MAX))
	if Log.dirty then
		Log.dirty = false
		local from = math.max(1, #Log.lines - 16)
		local t = {}
		for i = from, #Log.lines do table.insert(t, Log.lines[i]) end
		Gui.logBlock.Text = table.concat(t, "\n")
	end
	if Gui.resultsDirty then Gui.renderResults() end
	if Gui.feedDirty then Gui.renderFeed() end
end

-------------------------------------------------- controller
local function tick()
	local m = Runtime.mode
	if m == "finder" then
		if not Runtime.arrivedDone then
			Runtime.arrivedDone = true
			if finderArrival() then return end
		end
		if Runtime.mode == "finder" then hopAttempt() end
	elseif m == "scanner" then
		if not Runtime.arrivedDone then
			Runtime.arrivedDone = true
			scannerArrival()
		end
		if Runtime.mode == "scanner" then hopAttempt() end
	elseif m == "joiner" then
		if not Runtime.paused and not Joiner.busy and Runtime.sub ~= "scan" then Runtime.sub = "listen" end
		Relay.service()
		Feed.prune()
		Joiner.consider()
		task.wait(0.2)
	else
		task.wait(0.3)
	end
end

local Api = {}
function Api.showGui()
	if Gui.main then
		Gui.main.Visible = true
		Gui.mini.Visible = false
	end
end
function Api.stop()
	if Runtime.mode ~= "idle" then setMode("idle") end
	Runtime.alive = false
	for _, c in ipairs(Conns) do pcall(function() c:Disconnect() end) end
	ESP.clear()
	Relay.disconnect()
	if Gui.sg then pcall(function() Gui.sg:Destroy() end) end
	if Gui.espFolder then pcall(function() Gui.espFolder:Destroy() end) end
	ENV.__WEXFINDER_RUNNING = nil
	print("[WexFinder] ukončeno")
end
Api.scan = scanNow
Api.dump = function() return Diag.dump() end
Api.setMode = setMode
Api.core = Core
Api._debug = {
	Runtime = Runtime, State = State, Settings = Settings, Feed = Feed, Relay = Relay, Joiner = Joiner,
	TP = TP, Pool = Pool, Gui = Gui, ESP = ESP, Log = Log, tick = tick, refresh = function() refresh() end,
	getFilter = function() return Filter end, saveSettings = saveSettings,
}
ENV.__WEXFINDER_RUNNING = Api

Gui.build()
log("WexHub Finder " .. Core.VERSION .. " načten (" .. execName() .. ").")
if not REQUEST then log("Executor nemá request(): server list jde jen přes HttpGet, relay POST nepojede.") end
if not Store.ok() then log("Executor nemá writefile/readfile: nastavení a stav se po skoku neuloží.") end
if not QUEUE then log("Executor nemá queue_on_teleport: dej skript do Autoexecute.") end
if Runtime.mode ~= "idle" then log("Pokračuji v režimu " .. MODE_NAMES[Runtime.mode] .. ".") end
arrivalCheck()
refresh()

task.spawn(function()
	while Runtime.alive do
		local ok, err = pcall(tick)
		if not ok then
			log("Chyba smyčky: " .. tostring(err))
			task.wait(1)
		end
		task.wait(0.05)
	end
end)

task.spawn(function()
	while Runtime.alive do
		pcall(refresh)
		task.wait(0.5)
	end
end)
