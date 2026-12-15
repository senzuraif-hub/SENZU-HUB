--[[
	CarTHub v1.0.0 — Server Rejoiner pro Steal a Brainrot
	Určeno pro Delta Executor (funguje i v dalších executorech se standardními funkcemi).

	SPUŠTĚNÍ
	  Zkopíruj CELÝ tento soubor do Delta a dej Execute. Okno CarTHub se otevře
	  uprostřed obrazovky.

	CO DĚLÁ
	  • Server Rejoiner: po zapnutí přepínače přechází mezi veřejnými servery stejné
	    hry. Server vybírá z veřejného seznamu Roblox API (games.roblox.com) a připojí
	    tě přes TeleportService:TeleportToPlaceInstance.
	  • Po přechodu se CarTHub sám znovu spustí (queue_on_teleport) a pokračuje, dokud
	    přepínač nevypneš. Nastavení se ukládá do workspace executoru (složka CarTHub).
	  • Ochrany: nastavitelná doba v serveru, min. 8 s mezi pokusy, max. 20 pokusů za
	    10 minut, rostoucí čekání po chybě a samovypnutí po 6 chybách za sebou.

	OVLÁDÁNÍ
	  • Okno posuneš tažením za horní lištu, tlačítko × ho schová do plovoucího „C“.
	  • Plovoucí tlačítko jde přetáhnout, ťuknutím okno znovu otevřeš.
	  • Na PC okno skryje/ukáže klávesa RightShift.
	  • „Ukončit CarTHub“ (2× ťuknout) skript úplně vypne včetně rejoineru.

	Celý skript je uložený jako text v CARTHUB_SOURCE, aby ho šlo po teleportu znovu
	spustit. Nastavitelné hodnoty jsou v tabulce CONFIG na začátku tohoto textu.
]]

local CARTHUB_SOURCE =[==========[
-- CarTHub – jádro skriptu. Spouští ho vnější obal CarTHub.lua (nebo fronta po teleportu).
-- Parametry: (vlastní zdrojový text, režim "manual"/"teleport", přenesený stav JSON)
local selfSourceArg, launchModeArg, carriedStateArg = ...

local VERSION = "1.0.0"
local SELF_SOURCE = (type(selfSourceArg) == "string" and selfSourceArg ~= "") and selfSourceArg or nil
local LAUNCH_MODE = (launchModeArg == "teleport") and "teleport" or "manual"
local CARRIED_STATE = (type(carriedStateArg) == "string" and carriedStateArg ~= "") and carriedStateArg or nil

--------------------------------------------------------------------------------
-- Hra a konfigurace (všechny nastavitelné hodnoty na jednom místě)
--------------------------------------------------------------------------------
-- Ověřeno 2026-12-15: stránka roblox.com/games/109983668079237/Steal-a-Brainrot
-- (tvůrce SpyderSammy) a veřejné API games.roblox.com vrátilo pro toto Place ID
-- servery s maxPlayers = 8. Teleporty vždy používají game.PlaceId zjištěné za běhu,
-- tahle hodnota slouží jen ke kontrole, že jsi ve správné hře.
local TARGET_GAME = { placeId = 109983668079237, name = "Steal a Brainrot" }

local CONFIG = {
	folder = "CarTHub",
	settingsFile = "CarTHub/settings.json",
	coreFile = "CarTHub/core.lua",
	settingsFallbackFile = "CarTHub_settings.json",
	coreFallbackFile = "CarTHub_core.lua",
	serversUrl = "https://games.roblox.com/v1/games/%d/servers/Public?sortOrder=%s&excludeFullGames=true&limit=100",

	defaultDwell = 30, -- výchozí doba v serveru před dalším přechodem (s)
	minDwell = 10,
	maxDwell = 600,
	enableGrace = 3, -- po zapnutí přepínače: první pokus za 3 s
	minSpacing = 8, -- min. rozestup dvou pokusů o teleport (s), platí i přes servery
	rateWindow = 600, -- okno limitu pokusů: 10 min
	maxAttemptsPerWindow = 20, -- max. pokusů o teleport za okno
	backoffBase = 6, -- první čekání po chybě (s), pak se zdvojnásobuje
	backoffMax = 120,
	maxConsecutiveFailures = 6, -- po tolika chybách za sebou se rejoiner sám vypne
	apiCooldown = 60, -- pauza dotazů na Roblox API po odpovědi 429
	teleportNoResponse = 25, -- Roblox teleport vůbec nezahájil (žádný TeleportState)
	teleportHardTimeout = 75, -- teleport běží, ale nedokončil se
	serverCacheTTL = 120, -- jak dlouho platí stažený seznam serverů (s)
	maxPagesPerAttempt = 3,
	topPick = 8, -- režimy Plnější/Prázdnější: náhodně z 8 nejvhodnějších
	visitedTTL = 2700, -- 45 min se do navštíveného serveru nevracíme
	maxVisited = 150,
	pendingMaxAge = 600,
	logLines = 8,
	baseWidth = 380,
	baseHeight = 490,
}

--[[CARTHUB_LOGIC_BEGIN]]
--------------------------------------------------------------------------------
-- Čistá logika bez Roblox API (testovatelná mimo hru)
--------------------------------------------------------------------------------
local Logic = {}

function Logic.clamp(n, lo, hi)
	if n ~= n then
		return lo
	end
	if n < lo then
		return lo
	end
	if n > hi then
		return hi
	end
	return n
end

function Logic.isNumber(v)
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function Logic.isServerId(v)
	return type(v) == "string" and #v >= 8 and #v <= 64 and string.match(v, "^[%w%-]+$") ~= nil
end

function Logic.shortId(id)
	if type(id) ~= "string" or id == "" then
		return "?"
	end
	return string.sub(id, 1, 8)
end

function Logic.formatClock(seconds)
	seconds = math.max(0, math.floor(seconds))
	local h = math.floor(seconds / 3600)
	local m = math.floor((seconds % 3600) / 60)
	local s = seconds % 60
	if h > 0 then
		return string.format("%d:%02d:%02d", h, m, s)
	end
	return string.format("%d:%02d", m, s)
end

function Logic.formatDwell(seconds)
	seconds = math.floor(seconds)
	if seconds < 60 then
		return string.format("%d s", seconds)
	end
	local m = math.floor(seconds / 60)
	local s = seconds % 60
	if s == 0 then
		return string.format("%d min", m)
	end
	return string.format("%d min %d s", m, s)
end

-- Do 60 s krok 5 s, nad 60 s krok 30 s.
function Logic.snapDwell(v, minV, maxV)
	v = math.floor(v + 0.5)
	if v <= 60 then
		v = math.floor(v / 5 + 0.5) * 5
	else
		v = math.floor(v / 30 + 0.5) * 30
	end
	return Logic.clamp(v, minV, maxV)
end

function Logic.stepDwell(value, direction, minV, maxV)
	local v
	if direction > 0 then
		if value < 60 then
			v = math.min(value + 5, 60)
		else
			v = value + 30
		end
	else
		if value > 60 then
			v = math.max(value - 30, 60)
		else
			v = value - 5
		end
	end
	return Logic.clamp(v, minV, maxV)
end

-- Odpověď games.roblox.com/v1/games/{placeId}/servers/Public → seznam {id, playing, maxPlayers}
function Logic.parseServerPage(decoded)
	if type(decoded) ~= "table" then
		return nil, nil, "neplatná odpověď Roblox API"
	end
	if type(decoded.errors) == "table" then
		local first = decoded.errors[1]
		local message = "neznámá chyba"
		if type(first) == "table" and type(first.message) == "string" then
			message = first.message
		end
		return nil, nil, "Roblox API: " .. message
	end
	if type(decoded.data) ~= "table" then
		return nil, nil, "Roblox API nevrátilo seznam serverů"
	end
	local list = {}
	for _, entry in ipairs(decoded.data) do
		if
			type(entry) == "table"
			and Logic.isServerId(entry.id)
			and Logic.isNumber(entry.playing)
			and Logic.isNumber(entry.maxPlayers)
			and entry.maxPlayers > 0
		then
			list[#list + 1] = {
				id = entry.id,
				playing = math.floor(entry.playing),
				maxPlayers = math.floor(entry.maxPlayers),
			}
		end
	end
	local cursor = nil
	if type(decoded.nextPageCursor) == "string" and decoded.nextPageCursor ~= "" then
		cursor = decoded.nextPageCursor
	end
	return list, cursor, nil
end

-- Navštívené servery: nejnovější první, bez duplicit, jen platné a ne starší než ttl.
function Logic.pruneVisited(visited, now, ttl, maxCount)
	local valid = {}
	if type(visited) == "table" then
		for _, v in ipairs(visited) do
			if
				type(v) == "table"
				and Logic.isServerId(v.id)
				and Logic.isNumber(v.t)
				and v.t <= now + 60
				and now - v.t < ttl
			then
				valid[#valid + 1] = { id = v.id, t = v.t }
			end
		end
	end
	table.sort(valid, function(a, b)
		return a.t > b.t
	end)
	local kept, seen = {}, {}
	for _, v in ipairs(valid) do
		if not seen[v.id] and #kept < maxCount then
			seen[v.id] = true
			kept[#kept + 1] = v
		end
	end
	return kept
end

function Logic.addVisited(visited, id, now, ttl, maxCount)
	local list = {}
	if Logic.isServerId(id) then
		list[1] = { id = id, t = now }
	end
	if type(visited) == "table" then
		for _, v in ipairs(visited) do
			list[#list + 1] = v
		end
	end
	return Logic.pruneVisited(list, now, ttl, maxCount)
end

function Logic.visitedSet(visited)
	local set = {}
	for _, v in ipairs(visited) do
		set[v.id] = true
	end
	return set
end

function Logic.pruneTimestamps(list, now, window)
	local kept = {}
	if type(list) == "table" then
		for _, t in ipairs(list) do
			if Logic.isNumber(t) and t <= now + 60 and now - t < window then
				kept[#kept + 1] = t
			end
		end
	end
	table.sort(kept)
	return kept
end

-- 0 = pokus je povolený; jinak počet sekund, než se v okně uvolní místo.
function Logic.rateLimitWait(log, now, window, maxCount)
	local recent = Logic.pruneTimestamps(log, now, window)
	if #recent < maxCount then
		return 0
	end
	local pivot = recent[#recent - maxCount + 1]
	return math.max(1, math.ceil(pivot + window - now))
end

function Logic.spacingWait(log, now, spacing)
	local last = nil
	if type(log) == "table" then
		for _, t in ipairs(log) do
			if Logic.isNumber(t) and t <= now + 60 and (last == nil or t > last) then
				last = t
			end
		end
	end
	if last == nil then
		return 0
	end
	local w = spacing - (now - last)
	if w <= 0 then
		return 0
	end
	return math.ceil(w)
end

-- Rostoucí čekání po chybách: base, 2×base, 4×base… (±15 % náhodně), max maxSeconds.
function Logic.backoffSeconds(failures, base, maxSeconds, jitter01)
	local n = math.max(1, math.floor(failures))
	local raw = base * (2 ^ (n - 1))
	local j = 1 + (Logic.clamp(jitter01 or 0.5, 0, 1) - 0.5) * 0.3
	return Logic.clamp(math.floor(raw * j + 0.5), base, maxSeconds)
end

function Logic.sortOrderFor(mode)
	if mode == "emptier" then
		return "Asc"
	end
	return "Desc"
end

-- Vybere server: ne aktuální, ne nedávno navštívený, ne plný.
-- Přednost mají servery s aspoň 2 volnými místy (menší šance na "server je plný").
function Logic.pickServer(servers, currentJobId, visitedSet, mode, randomInt, topCount)
	local candidates = {}
	for _, s in ipairs(servers) do
		if s.id ~= currentJobId and not visitedSet[s.id] and s.playing < s.maxPlayers then
			candidates[#candidates + 1] = s
		end
	end
	if #candidates == 0 then
		return nil
	end
	local roomy = {}
	for _, s in ipairs(candidates) do
		if s.maxPlayers - s.playing >= 2 then
			roomy[#roomy + 1] = s
		end
	end
	if #roomy > 0 then
		candidates = roomy
	end
	if mode == "fuller" or mode == "emptier" then
		table.sort(candidates, function(a, b)
			if a.playing ~= b.playing then
				if mode == "fuller" then
					return a.playing > b.playing
				end
				return a.playing < b.playing
			end
			return a.id < b.id
		end)
		return candidates[randomInt(math.min(#candidates, topCount))]
	end
	return candidates[randomInt(#candidates)]
end

-- Enum.TeleportResult → co to znamená a jak dlouho počkat.
-- counts = započítat do chyb za sebou; retryAfter = nil → rostoucí čekání.
Logic.TELEPORT_RESULTS = {
	GameFull = { text = "server je plný", counts = true, retryAfter = 4 },
	GameNotFound = { text = "server už neexistuje", counts = true, retryAfter = 4 },
	GameEnded = { text = "server se mezitím ukončil", counts = true, retryAfter = 4 },
	Unauthorized = { text = "Roblox teleport do tohoto serveru nepovolil", counts = true, retryAfter = 15 },
	Flooded = { text = "Roblox brzdí teleporty (příliš mnoho požadavků)", counts = true, retryAfter = 90 },
	IsTeleporting = { text = "teleport už probíhá", counts = false, retryAfter = 10 },
	Failure = { text = "teleport selhal", counts = true, retryAfter = nil },
}

function Logic.describeTeleportResult(name)
	local info = Logic.TELEPORT_RESULTS[name]
	if info then
		return info
	end
	return { text = "teleport selhal (" .. tostring(name) .. ")", counts = true, retryAfter = nil }
end

Logic.MODES = { random = true, fuller = true, emptier = true }
Logic.PENDING_KINDS = { hop = true, rejoin = true, matchmaking = true }

function Logic.defaultSettings(defaultDwell)
	return {
		schema = 1,
		savedAt = 0,
		rejoinerEnabled = false,
		autoReload = true,
		dwellSeconds = defaultDwell,
		serverMode = "random",
		window = { x = 0, y = 0, open = true },
		fab = { x = 0, y = 0, placed = false },
		visited = {},
		hopLog = {},
		stats = { confirmed = 0, failed = 0 },
		-- volitelné: pendingHop, serverCache
	}
end

-- Cokoliv načteného ze souboru se ověří; neplatné hodnoty se nahradí výchozími.
function Logic.sanitizeSettings(raw, now, limits)
	local s = Logic.defaultSettings(limits.defaultDwell)
	if type(raw) ~= "table" then
		return s
	end
	if Logic.isNumber(raw.savedAt) then
		s.savedAt = raw.savedAt
	end
	if type(raw.rejoinerEnabled) == "boolean" then
		s.rejoinerEnabled = raw.rejoinerEnabled
	end
	if type(raw.autoReload) == "boolean" then
		s.autoReload = raw.autoReload
	end
	if Logic.isNumber(raw.dwellSeconds) then
		s.dwellSeconds = Logic.snapDwell(raw.dwellSeconds, limits.minDwell, limits.maxDwell)
	end
	if type(raw.serverMode) == "string" and Logic.MODES[raw.serverMode] then
		s.serverMode = raw.serverMode
	end
	if type(raw.window) == "table" then
		if Logic.isNumber(raw.window.x) then
			s.window.x = Logic.clamp(math.floor(raw.window.x), -5000, 5000)
		end
		if Logic.isNumber(raw.window.y) then
			s.window.y = Logic.clamp(math.floor(raw.window.y), -5000, 5000)
		end
		if type(raw.window.open) == "boolean" then
			s.window.open = raw.window.open
		end
	end
	if type(raw.fab) == "table" then
		if Logic.isNumber(raw.fab.x) then
			s.fab.x = Logic.clamp(math.floor(raw.fab.x), 0, 10000)
		end
		if Logic.isNumber(raw.fab.y) then
			s.fab.y = Logic.clamp(math.floor(raw.fab.y), 0, 10000)
		end
		if type(raw.fab.placed) == "boolean" then
			s.fab.placed = raw.fab.placed
		end
	end
	s.visited = Logic.pruneVisited(raw.visited, now, limits.visitedTTL, limits.maxVisited)
	s.hopLog = Logic.pruneTimestamps(raw.hopLog, now, limits.rateWindow)
	if type(raw.stats) == "table" then
		if Logic.isNumber(raw.stats.confirmed) then
			s.stats.confirmed = math.max(0, math.floor(raw.stats.confirmed))
		end
		if Logic.isNumber(raw.stats.failed) then
			s.stats.failed = math.max(0, math.floor(raw.stats.failed))
		end
	end
	local p = raw.pendingHop
	if
		type(p) == "table"
		and type(p.from) == "string"
		and type(p.to) == "string"
		and Logic.isNumber(p.t)
		and Logic.PENDING_KINDS[p.kind]
		and p.t <= now + 60
		and now - p.t < limits.pendingMaxAge
	then
		s.pendingHop = { from = p.from, to = p.to, t = p.t, kind = p.kind }
	end
	local c = raw.serverCache
	if
		type(c) == "table"
		and Logic.isNumber(c.t)
		and c.t <= now + 60
		and now - c.t < limits.serverCacheTTL
		and (c.order == "Asc" or c.order == "Desc")
	then
		local list = Logic.parseServerPage({ data = c.list })
		if list then
			local cursor = nil
			if type(c.cursor) == "string" and c.cursor ~= "" then
				cursor = c.cursor
			end
			s.serverCache = { t = c.t, order = c.order, list = list, cursor = cursor }
		end
	end
	return s
end

function Logic.longBracket(level)
	local eq = string.rep("=", level)
	return "[" .. eq .. "[", "]" .. eq .. "]"
end

-- Kód pro queue_on_teleport s celým jádrem uvnitř (když executor nemá soubory).
-- Nový řádek za otevírací závorkou Lua zahodí, takže s == source přesně.
function Logic.buildEmbeddedLoader(source, carriedJson)
	local open, close = Logic.longBracket(10)
	if string.find(source, close, 1, true) then
		return nil
	end
	local parts = {
		"local s=",
		open,
		"\n",
		source,
		close,
		" local f,e=loadstring(s,'=CarTHub') if not f then warn('[CarTHub] '..tostring(e)) return end",
		" local ok,err=pcall(f,s,'teleport'",
	}
	if carriedJson then
		local open2, close2 = Logic.longBracket(11)
		if string.find(carriedJson, close2, 1, true) then
			return nil
		end
		parts[#parts + 1] = "," .. open2 .. "\n" .. carriedJson .. close2
	end
	parts[#parts + 1] = ") if not ok then warn('[CarTHub] '..tostring(err)) end"
	return table.concat(parts)
end

-- Krátký kód pro queue_on_teleport: jádro se načte ze souboru ve workspace executoru.
function Logic.buildFileLoader(path)
	return "local ok,s=pcall(readfile,'"
		.. path
		.. "') if ok and type(s)=='string' and s~='' then"
		.. " local f,e=loadstring(s,'=CarTHub') if not f then warn('[CarTHub] '..tostring(e)) return end"
		.. " local ok2,err=pcall(f,s,'teleport') if not ok2 then warn('[CarTHub] '..tostring(err)) end"
		.. " else warn('[CarTHub] soubor "
		.. path
		.. " nejde načíst') end"
end
--[[CARTHUB_LOGIC_END]]

--------------------------------------------------------------------------------
-- 1) Počkat na načtení hry, služby
--------------------------------------------------------------------------------
if not game:IsLoaded() then
	game.Loaded:Wait()
end

local Players = game:GetService("Players")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

local LocalPlayer = Players.LocalPlayer
while not LocalPlayer do
	task.wait(0.1)
	LocalPlayer = Players.LocalPlayer
end

--------------------------------------------------------------------------------
-- 2) Funkce executoru – zjišťují se za běhu, nic se nepředpokládá
--------------------------------------------------------------------------------
local function firstFunction(...)
	for i = 1, select("#", ...) do
		local candidate = select(i, ...)
		if type(candidate) == "function" then
			return candidate
		end
	end
	return nil
end

local Env = (type(getgenv) == "function" and getgenv()) or _G

local Exec = {
	queueOnTeleport = firstFunction(queue_on_teleport, queueonteleport),
	request = firstFunction(request, http_request, (type(http) == "table" and http.request) or nil),
	writefile = firstFunction(writefile),
	readfile = firstFunction(readfile),
	isfile = firstFunction(isfile),
	isfolder = firstFunction(isfolder),
	makefolder = firstFunction(makefolder),
	gethui = firstFunction(gethui),
	hasHttpGet = false,
}
do
	local ok, method = pcall(function()
		return game.HttpGet
	end)
	Exec.hasHttpGet = ok and type(method) == "function"
end
Exec.hasHttp = Exec.request ~= nil or Exec.hasHttpGet

--------------------------------------------------------------------------------
-- 3) Jen jedna instance CarTHubu
--------------------------------------------------------------------------------
local function guiContainers()
	local list = {}
	if Exec.gethui then
		local ok, hui = pcall(Exec.gethui)
		if ok and typeof(hui) == "Instance" then
			list[#list + 1] = hui
		end
	end
	local okCore, core = pcall(function()
		return game:GetService("CoreGui")
	end)
	if okCore and core then
		list[#list + 1] = core
	end
	local playerGui = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if playerGui then
		list[#list + 1] = playerGui
	end
	return list
end

local function findExistingGuis()
	local found = {}
	for _, container in ipairs(guiContainers()) do
		local ok, children = pcall(function()
			return container:GetChildren()
		end)
		if ok then
			for _, child in ipairs(children) do
				if child:IsA("ScreenGui") and child:GetAttribute("CarTHubRoot") == true then
					found[#found + 1] = child
				end
			end
		end
	end
	return found
end

local previous = Env.__CarTHub
if type(previous) == "table" and previous.alive == true then
	if LAUNCH_MODE == "teleport" then
		-- V tomto serveru už CarTHub běží (např. z auto-execute) – nic se nezdvojuje.
		return
	end
	if type(previous.unload) == "function" then
		pcall(previous.unload, "nahrazeno novým spuštěním", true)
	end
end
for _, oldGui in ipairs(findExistingGuis()) do
	if LAUNCH_MODE == "teleport" then
		return
	end
	pcall(function()
		oldGui:Destroy()
	end)
end

local Controller = { alive = true, version = VERSION }
Env.__CarTHub = Controller

local connections = {}
local function connect(signal, handler)
	local connection = signal:Connect(handler)
	connections[#connections + 1] = connection
	return connection
end

local unload -- (reason, keepRejoiner)
local setRejoinerEnabled -- (enabled)
local setWindowOpen -- (open, animate)

--------------------------------------------------------------------------------
-- 4) Záznam událostí (posledních pár řádků v GUI + konzole executoru)
--------------------------------------------------------------------------------
local Log = { entries = {}, labels = {} }
local LEVEL_COLORS = { info = "9AA0B4", ok = "22C55E", warn = "F59E0B", error = "F87171" }

local function escapeRich(text)
	local s = string.gsub(text, "&", "&amp;")
	s = string.gsub(s, "<", "&lt;")
	s = string.gsub(s, ">", "&gt;")
	return s
end

local function clockText()
	local d = os.date("*t")
	return string.format("%02d:%02d:%02d", d.hour, d.min, d.sec)
end

function Log.render()
	for i, label in ipairs(Log.labels) do
		local entry = Log.entries[i]
		if entry then
			label.Text = string.format(
				'<font color="#5C6275">%s</font>  <font color="#%s">%s</font>',
				entry.time,
				LEVEL_COLORS[entry.level] or LEVEL_COLORS.info,
				escapeRich(entry.text)
			)
			label.Visible = true
		else
			label.Text = ""
			label.Visible = false
		end
	end
end

local function log(level, text)
	text = tostring(text)
	table.insert(Log.entries, 1, { time = clockText(), level = level, text = text })
	while #Log.entries > CONFIG.logLines do
		table.remove(Log.entries)
	end
	print("[CarTHub] " .. text)
	Log.render()
end

--------------------------------------------------------------------------------
-- 5) Nastavení: ukládá se lokálně v zařízení (workspace executoru)
--------------------------------------------------------------------------------
local Store = { available = false, path = nil, corePath = nil, coreSaved = false, dirty = false, problem = nil }

if Exec.writefile and Exec.readfile and Exec.isfile then
	Store.available = true
	Store.path = CONFIG.settingsFallbackFile
	Store.corePath = CONFIG.coreFallbackFile
	if Exec.isfolder and Exec.makefolder then
		local ok = pcall(function()
			if not Exec.isfolder(CONFIG.folder) then
				Exec.makefolder(CONFIG.folder)
			end
		end)
		if ok then
			Store.path = CONFIG.settingsFile
			Store.corePath = CONFIG.coreFile
		end
	end
else
	Store.problem = "executor nemá writefile/readfile"
end

local function decodeJson(text)
	local ok, decoded = pcall(function()
		return HttpService:JSONDecode(text)
	end)
	if ok then
		return decoded
	end
	return nil
end

local function readSettingsFile()
	if not Store.available then
		return nil
	end
	local okExists, exists = pcall(Exec.isfile, Store.path)
	if not okExists or not exists then
		return nil
	end
	local okRead, content = pcall(Exec.readfile, Store.path)
	if not okRead or type(content) ~= "string" or content == "" then
		return nil
	end
	local decoded = decodeJson(content)
	if decoded == nil then
		Store.problem = "soubor nastavení byl poškozený – použity výchozí hodnoty"
	end
	return decoded
end

local rawSettings = readSettingsFile()
if rawSettings == nil and CARRIED_STATE then
	rawSettings = decodeJson(CARRIED_STATE)
end
local Settings = Logic.sanitizeSettings(rawSettings, os.time(), CONFIG)

local function saveSettingsNow()
	Store.dirty = false
	if not Store.available then
		return false
	end
	Settings.savedAt = os.time()
	local okEncode, encoded = pcall(function()
		return HttpService:JSONEncode(Settings)
	end)
	if not okEncode then
		Store.problem = "nastavení nejde převést na JSON"
		return false
	end
	local okWrite, writeError = pcall(Exec.writefile, Store.path, encoded)
	if not okWrite then
		Store.problem = "zápis nastavení selhal: " .. tostring(writeError)
		return false
	end
	return true
end

local function markDirty()
	Store.dirty = true
end

-- Jádro se uloží do workspace, aby ho fronta po teleportu načetla krátkým kódem.
local function saveCoreFile()
	if not (Store.available and SELF_SOURCE) then
		return false
	end
	local ok = pcall(Exec.writefile, Store.corePath, SELF_SOURCE)
	Store.coreSaved = ok
	return ok
end

--------------------------------------------------------------------------------
-- 6) Vzhled a stavební prvky GUI
--------------------------------------------------------------------------------
local THEME = {
	bg = Color3.fromRGB(10, 11, 15),
	bgTop = Color3.fromRGB(23, 25, 34),
	panel = Color3.fromRGB(19, 21, 28),
	panelHi = Color3.fromRGB(30, 33, 43),
	panelHover = Color3.fromRGB(40, 44, 57),
	panelPress = Color3.fromRGB(24, 26, 34),
	inset = Color3.fromRGB(13, 14, 19),
	stroke = Color3.fromRGB(44, 48, 62),
	text = Color3.fromRGB(236, 238, 245),
	muted = Color3.fromRGB(150, 156, 174),
	faint = Color3.fromRGB(98, 104, 122),
	accentA = Color3.fromRGB(34, 211, 238),
	accentB = Color3.fromRGB(139, 92, 246),
	good = Color3.fromRGB(34, 197, 94),
	warn = Color3.fromRGB(245, 158, 11),
	bad = Color3.fromRGB(248, 113, 113),
	off = Color3.fromRGB(56, 60, 76),
	white = Color3.fromRGB(255, 255, 255),
	gradientIdle = Color3.fromRGB(222, 222, 222),
	gradientHover = Color3.fromRGB(255, 255, 255),
	gradientPress = Color3.fromRGB(186, 186, 186),
}

local FONT = {
	regular = Enum.Font.BuilderSans,
	medium = Enum.Font.BuilderSansMedium,
	bold = Enum.Font.BuilderSansBold,
	heavy = Enum.Font.BuilderSansExtraBold,
	mono = Enum.Font.RobotoMono,
}

local function tween(instance, duration, goal, style, direction)
	local info = TweenInfo.new(duration, style or Enum.EasingStyle.Quad, direction or Enum.EasingDirection.Out)
	local tweenObject = TweenService:Create(instance, info, goal)
	tweenObject:Play()
	return tweenObject
end

local function addCorner(parent, radius)
	local corner = Instance.new("UICorner")
	corner.CornerRadius = radius
	corner.Parent = parent
	return corner
end

local function addStroke(parent, color, thickness, transparency)
	local stroke = Instance.new("UIStroke")
	stroke.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	stroke.Color = color
	stroke.Thickness = thickness
	stroke.Transparency = transparency or 0
	stroke.Parent = parent
	return stroke
end

local function addGradient(parent, colorA, colorB, rotation)
	local gradient = Instance.new("UIGradient")
	gradient.Color = ColorSequence.new(colorA, colorB)
	gradient.Rotation = rotation or 0
	gradient.Parent = parent
	return gradient
end

local function addPadding(parent, top, right, bottom, left)
	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, top)
	padding.PaddingRight = UDim.new(0, right)
	padding.PaddingBottom = UDim.new(0, bottom)
	padding.PaddingLeft = UDim.new(0, left)
	padding.Parent = parent
	return padding
end

local function addList(parent, direction, gap)
	local layout = Instance.new("UIListLayout")
	layout.FillDirection = direction
	layout.Padding = UDim.new(0, gap)
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Parent = parent
	return layout
end

local function newFrame(o)
	local frame = Instance.new("Frame")
	frame.Name = o.name
	frame.BorderSizePixel = 0
	frame.BackgroundColor3 = o.color or THEME.panel
	frame.BackgroundTransparency = o.transparency or 0
	frame.Size = o.size or UDim2.new(1, 0, 1, 0)
	if o.position then
		frame.Position = o.position
	end
	if o.anchor then
		frame.AnchorPoint = o.anchor
	end
	if o.order then
		frame.LayoutOrder = o.order
	end
	if o.autoY then
		frame.AutomaticSize = Enum.AutomaticSize.Y
	end
	if o.zIndex then
		frame.ZIndex = o.zIndex
	end
	frame.Parent = o.parent
	return frame
end

local function newLabel(o)
	local label = Instance.new("TextLabel")
	label.Name = o.name
	label.BackgroundTransparency = 1
	label.BorderSizePixel = 0
	label.Text = o.text or ""
	label.Font = o.font or FONT.regular
	label.TextSize = o.textSize or 14
	label.TextColor3 = o.color or THEME.text
	label.TextXAlignment = o.xAlign or Enum.TextXAlignment.Left
	label.TextYAlignment = o.yAlign or Enum.TextYAlignment.Center
	label.TextWrapped = o.wrap == true
	label.RichText = o.rich == true
	if o.truncate then
		label.TextTruncate = Enum.TextTruncate.AtEnd
	end
	label.Size = o.size or UDim2.new(1, 0, 0, 18)
	if o.position then
		label.Position = o.position
	end
	if o.anchor then
		label.AnchorPoint = o.anchor
	end
	if o.order then
		label.LayoutOrder = o.order
	end
	if o.autoY then
		label.AutomaticSize = Enum.AutomaticSize.Y
	end
	if o.zIndex then
		label.ZIndex = o.zIndex
	end
	label.Parent = o.parent
	return label
end

local function newButton(o)
	local button = Instance.new("TextButton")
	button.Name = o.name
	button.AutoButtonColor = false
	button.BorderSizePixel = 0
	button.BackgroundColor3 = o.color or THEME.panelHi
	button.BackgroundTransparency = o.transparency or 0
	button.Text = o.text or ""
	button.Font = o.font or FONT.bold
	button.TextSize = o.textSize or 14
	button.TextColor3 = o.textColor or THEME.text
	button.Size = o.size or UDim2.new(1, 0, 0, 40)
	if o.position then
		button.Position = o.position
	end
	if o.anchor then
		button.AnchorPoint = o.anchor
	end
	if o.order then
		button.LayoutOrder = o.order
	end
	button.Parent = o.parent
	return button
end

-- Odezva tlačítek (myš i dotyk): barva se tweenuje na prvku `target`.
local function bindFeedback(button, target, normal, hover, pressed, isEnabled)
	local function enabled()
		return isEnabled == nil or isEnabled()
	end
	connect(button.MouseEnter, function()
		if enabled() then
			tween(target, 0.12, { BackgroundColor3 = hover })
		end
	end)
	connect(button.MouseLeave, function()
		tween(target, 0.15, { BackgroundColor3 = normal })
	end)
	connect(button.MouseButton1Down, function()
		if enabled() then
			tween(target, 0.06, { BackgroundColor3 = pressed })
		end
	end)
	connect(button.MouseButton1Up, function()
		tween(target, 0.15, { BackgroundColor3 = normal })
	end)
end

-- Tlačítko s barevným přechodem: přechod je na podkladu, text zůstává bílý.
local function newPrimaryButton(o)
	local button = newButton({
		name = o.name,
		parent = o.parent,
		size = o.size,
		position = o.position,
		transparency = 1,
		text = "",
	})
	local fill = newFrame({ name = "Fill", parent = button, color = THEME.gradientIdle, zIndex = 1 })
	addCorner(fill, UDim.new(0, 10))
	addGradient(fill, THEME.accentA, THEME.accentB, 0)
	local label = newLabel({
		name = "Label",
		parent = button,
		text = o.text,
		size = UDim2.new(1, 0, 1, 0),
		font = FONT.bold,
		textSize = 15,
		color = THEME.white,
		xAlign = Enum.TextXAlignment.Center,
		zIndex = 2,
	})
	return button, fill, label
end

-- Přepínač ON/OFF. onRequest(nováHodnota) rozhodne, jestli se přepne (zavolá set).
local function newToggle(parent, initial, onRequest)
	local track = newButton({
		name = "Toggle",
		parent = parent,
		size = UDim2.fromOffset(54, 30),
		position = UDim2.new(1, 0, 0.5, 0),
		anchor = Vector2.new(1, 0.5),
		color = THEME.off,
	})
	addCorner(track, UDim.new(1, 0))
	local glow = addGradient(track, THEME.accentA, THEME.accentB, 0)
	local knob = newFrame({
		name = "Knob",
		parent = track,
		size = UDim2.fromOffset(24, 24),
		position = UDim2.new(0, 3, 0.5, 0),
		anchor = Vector2.new(0, 0.5),
		color = Color3.fromRGB(246, 247, 251),
	})
	addCorner(knob, UDim.new(1, 0))
	local state = { value = initial == true, enabled = true }
	local function render(animate)
		local knobPosition = state.value and UDim2.new(1, -27, 0.5, 0) or UDim2.new(0, 3, 0.5, 0)
		local trackColor = state.value and THEME.white or THEME.off
		glow.Enabled = state.value
		track.BackgroundTransparency = state.enabled and 0 or 0.6
		knob.BackgroundTransparency = state.enabled and 0 or 0.5
		if animate then
			tween(knob, 0.2, { Position = knobPosition })
			tween(track, 0.2, { BackgroundColor3 = trackColor })
		else
			knob.Position = knobPosition
			track.BackgroundColor3 = trackColor
		end
	end
	render(false)
	connect(track.Activated, function()
		if state.enabled then
			onRequest(not state.value)
		end
	end)
	return {
		set = function(value, animate)
			state.value = value == true
			render(animate == true)
		end,
		get = function()
			return state.value
		end,
		setEnabled = function(enabled)
			state.enabled = enabled == true
			render(false)
		end,
	}
end

-- Krokovač hodnoty: [-] hodnota [+]
local function newStepper(parent, onStep)
	local holder = newFrame({
		name = "Stepper",
		parent = parent,
		size = UDim2.fromOffset(136, 36),
		position = UDim2.new(1, 0, 0.5, 0),
		anchor = Vector2.new(1, 0.5),
		color = THEME.inset,
	})
	addCorner(holder, UDim.new(0, 10))
	local minus = newButton({ name = "Minus", parent = holder, text = "-", size = UDim2.fromOffset(36, 36), textSize = 20 })
	addCorner(minus, UDim.new(0, 10))
	bindFeedback(minus, minus, THEME.panelHi, THEME.panelHover, THEME.panelPress)
	local plus = newButton({
		name = "Plus",
		parent = holder,
		text = "+",
		size = UDim2.fromOffset(36, 36),
		position = UDim2.new(1, -36, 0, 0),
		textSize = 20,
	})
	addCorner(plus, UDim.new(0, 10))
	bindFeedback(plus, plus, THEME.panelHi, THEME.panelHover, THEME.panelPress)
	local value = newLabel({
		name = "Value",
		parent = holder,
		size = UDim2.new(1, -72, 1, 0),
		position = UDim2.fromOffset(36, 0),
		font = FONT.bold,
		textSize = 14,
		xAlign = Enum.TextXAlignment.Center,
	})
	connect(minus.Activated, function()
		onStep(-1)
	end)
	connect(plus.Activated, function()
		onStep(1)
	end)
	return {
		setText = function(text)
			value.Text = text
		end,
	}
end

-- Přepínač mezi několika možnostmi (segmenty).
local function newSegmented(parent, order, options, initialKey, onSelect)
	local holder = newFrame({ name = "Segmented", parent = parent, size = UDim2.new(1, 0, 0, 38), color = THEME.inset, order = order })
	addCorner(holder, UDim.new(0, 10))
	addPadding(holder, 3, 3, 3, 3)
	addList(holder, Enum.FillDirection.Horizontal, 3)
	local buttons = {}
	local state = { selected = initialKey }
	local function render(animate)
		for _, option in ipairs(options) do
			local button = buttons[option.key]
			local on = option.key == state.selected
			local goal = {
				BackgroundTransparency = on and 0 or 1,
				TextColor3 = on and THEME.text or THEME.muted,
			}
			if animate then
				tween(button, 0.15, goal)
			else
				button.BackgroundTransparency = goal.BackgroundTransparency
				button.TextColor3 = goal.TextColor3
			end
		end
	end
	for index, option in ipairs(options) do
		local button = newButton({
			name = option.key,
			parent = holder,
			text = option.label,
			size = UDim2.new(1 / #options, -2, 1, 0),
			color = THEME.panelHi,
			textSize = 13,
			font = FONT.medium,
			order = index,
		})
		addCorner(button, UDim.new(0, 8))
		buttons[option.key] = button
		connect(button.Activated, function()
			if state.selected ~= option.key then
				state.selected = option.key
				render(true)
				onSelect(option.key, option.label)
			end
		end)
	end
	render(false)
	return {
		set = function(key)
			state.selected = key
			render(false)
		end,
	}
end

--------------------------------------------------------------------------------
-- 7) Hlavní okno
--------------------------------------------------------------------------------
local UI = {}

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "CarTHub"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.DisplayOrder = 1000
screenGui.ScreenInsets = Enum.ScreenInsets.CoreUISafeInsets
screenGui:SetAttribute("CarTHubRoot", true)
screenGui:SetAttribute("CarTHubVersion", VERSION)

local function isAlive()
	return Controller.alive and screenGui.Parent ~= nil
end

local main = newFrame({
	name = "Main",
	parent = screenGui,
	size = UDim2.fromOffset(CONFIG.baseWidth, CONFIG.baseHeight),
	position = UDim2.new(0.5, Settings.window.x, 0.5, Settings.window.y),
	anchor = Vector2.new(0.5, 0.5),
	color = THEME.white,
})
main.Active = true
addCorner(main, UDim.new(0, 16))
addGradient(main, THEME.bgTop, THEME.bg, 90)
local mainStroke = addStroke(main, THEME.white, 1.2, 0.45)
addGradient(mainStroke, THEME.accentA, THEME.accentB, 30)
local mainScale = Instance.new("UIScale")
mainScale.Parent = main

-- Horní lišta – za ni se okno posouvá
local titleBar = newFrame({ name = "TitleBar", parent = main, size = UDim2.new(1, 0, 0, 56), transparency = 1 })
titleBar.Active = true

local logo = newFrame({
	name = "Logo",
	parent = titleBar,
	size = UDim2.fromOffset(34, 34),
	position = UDim2.new(0, 16, 0.5, 0),
	anchor = Vector2.new(0, 0.5),
	color = THEME.white,
})
addCorner(logo, UDim.new(0, 10))
addGradient(logo, THEME.accentA, THEME.accentB, 45)
newLabel({
	name = "Glyph",
	parent = logo,
	text = "C",
	size = UDim2.new(1, 0, 1, 0),
	font = FONT.heavy,
	textSize = 20,
	color = THEME.white,
	xAlign = Enum.TextXAlignment.Center,
})

local titleLabel = newLabel({
	name = "Title",
	parent = titleBar,
	text = "CarTHub",
	position = UDim2.fromOffset(60, 10),
	size = UDim2.new(1, -112, 0, 22),
	font = FONT.heavy,
	textSize = 20,
	color = THEME.white,
})
addGradient(titleLabel, THEME.white, Color3.fromRGB(196, 181, 253), 0)
newLabel({
	name = "Subtitle",
	parent = titleBar,
	text = "Server Rejoiner  ·  " .. TARGET_GAME.name,
	position = UDim2.fromOffset(60, 32),
	size = UDim2.new(1, -112, 0, 14),
	textSize = 12,
	color = THEME.muted,
	truncate = true,
})

local closeButton = newButton({
	name = "Close",
	parent = titleBar,
	text = "×",
	size = UDim2.fromOffset(34, 34),
	position = UDim2.new(1, -16, 0.5, 0),
	anchor = Vector2.new(1, 0.5),
	textSize = 24,
	font = FONT.medium,
	textColor = THEME.muted,
})
addCorner(closeButton, UDim.new(0, 10))
bindFeedback(closeButton, closeButton, THEME.panelHi, THEME.panelHover, THEME.panelPress)

local divider = newFrame({
	name = "Divider",
	parent = main,
	size = UDim2.new(1, -32, 0, 1),
	position = UDim2.fromOffset(16, 56),
	color = THEME.white,
})
local dividerGradient = addGradient(divider, THEME.accentA, THEME.accentB, 0)
dividerGradient.Transparency = NumberSequence.new({
	NumberSequenceKeypoint.new(0, 1),
	NumberSequenceKeypoint.new(0.5, 0.35),
	NumberSequenceKeypoint.new(1, 1),
})

-- Posuvný obsah okna (na nízkých displejích se dá rolovat)
local body = Instance.new("ScrollingFrame")
body.Name = "Body"
body.BackgroundTransparency = 1
body.BorderSizePixel = 0
body.Position = UDim2.fromOffset(0, 57)
body.Size = UDim2.new(1, 0, 1, -57)
body.CanvasSize = UDim2.new(0, 0, 0, 0)
body.AutomaticCanvasSize = Enum.AutomaticSize.Y
body.ScrollingDirection = Enum.ScrollingDirection.Y
body.ElasticBehavior = Enum.ElasticBehavior.WhenScrollable
body.ScrollBarThickness = 3
body.ScrollBarImageColor3 = THEME.accentB
body.ScrollBarImageTransparency = 0.35
body.Parent = main
addPadding(body, 12, 16, 16, 16)
addList(body, Enum.FillDirection.Vertical, 10)

local function newCard(name, order, heading)
	local card = newFrame({ name = name, parent = body, size = UDim2.new(1, 0, 0, 0), order = order, autoY = true })
	addCorner(card, UDim.new(0, 12))
	addStroke(card, THEME.stroke, 1, 0.25)
	addPadding(card, 12, 14, 14, 14)
	addList(card, Enum.FillDirection.Vertical, 8)
	newLabel({
		name = "Heading",
		parent = card,
		text = heading,
		order = 0,
		size = UDim2.new(1, 0, 0, 14),
		font = FONT.bold,
		textSize = 12,
		color = THEME.faint,
	})
	return card
end

-- Karta 1: SERVER REJOINER (nejdůležitější, proto nahoře)
local rejoinCard = newCard("RejoinerCard", 1, "SERVER REJOINER")
local toggleRow = newFrame({ name = "ToggleRow", parent = rejoinCard, size = UDim2.new(1, 0, 0, 42), transparency = 1, order = 1 })
newLabel({ name = "Title", parent = toggleRow, text = "Server Rejoiner", size = UDim2.new(1, -70, 0, 22), font = FONT.bold, textSize = 17 })
newLabel({
	name = "Hint",
	parent = toggleRow,
	text = "Přechází mezi veřejnými servery této hry",
	position = UDim2.fromOffset(0, 23),
	size = UDim2.new(1, -70, 0, 16),
	textSize = 12,
	color = THEME.muted,
	truncate = true,
})
UI.rejoinToggle = newToggle(toggleRow, Settings.rejoinerEnabled, function(wanted)
	setRejoinerEnabled(wanted)
end)

local statusBox = newFrame({ name = "StatusBox", parent = rejoinCard, size = UDim2.new(1, 0, 0, 0), color = THEME.inset, order = 2, autoY = true })
addCorner(statusBox, UDim.new(0, 10))
addPadding(statusBox, 10, 12, 10, 30)
UI.statusDot = newFrame({ name = "Dot", parent = statusBox, size = UDim2.fromOffset(10, 10), position = UDim2.fromOffset(-19, 5), color = THEME.off })
addCorner(UI.statusDot, UDim.new(1, 0))
UI.statusText = newLabel({
	name = "Text",
	parent = statusBox,
	text = "",
	size = UDim2.new(1, 0, 0, 0),
	autoY = true,
	wrap = true,
	textSize = 14,
	font = FONT.medium,
	yAlign = Enum.TextYAlignment.Top,
})

local actionRow = newFrame({ name = "Actions", parent = rejoinCard, size = UDim2.new(1, 0, 0, 40), transparency = 1, order = 3 })
local hopButton, hopFill, hopLabel = newPrimaryButton({ name = "HopNow", parent = actionRow, text = "Přejít teď", size = UDim2.new(0.5, -5, 1, 0) })
UI.hopButton, UI.hopLabel = hopButton, hopLabel
UI.rejoinButton = newButton({
	name = "RejoinSame",
	parent = actionRow,
	text = "Rejoin",
	size = UDim2.new(0.5, -5, 1, 0),
	position = UDim2.new(0.5, 5, 0, 0),
	textSize = 15,
})
addCorner(UI.rejoinButton, UDim.new(0, 10))
addStroke(UI.rejoinButton, THEME.stroke, 1, 0)

-- Karta 2: STAV PŘIPOJENÍ (skutečné hodnoty, obnovují se 1× za sekundu)
local connectionCard = newCard("ConnectionCard", 2, "STAV PŘIPOJENÍ")
local function newInfoRow(order, key)
	local row = newFrame({ name = "Row" .. order, parent = connectionCard, size = UDim2.new(1, 0, 0, 20), transparency = 1, order = order })
	newLabel({ name = "Key", parent = row, text = key, size = UDim2.new(0.45, 0, 1, 0), textSize = 14, color = THEME.muted })
	return newLabel({
		name = "Value",
		parent = row,
		text = "…",
		size = UDim2.new(0.55, 0, 1, 0),
		position = UDim2.fromScale(0.45, 0),
		textSize = 14,
		font = FONT.medium,
		xAlign = Enum.TextXAlignment.Right,
		truncate = true,
		rich = true,
	})
end
UI.info = {
	game = newInfoRow(1, "Hra"),
	server = newInfoRow(2, "Server (JobId)"),
	serverType = newInfoRow(3, "Typ serveru"),
	players = newInfoRow(4, "Hráči"),
	ping = newInfoRow(5, "Ping"),
	uptime = newInfoRow(6, "V tomto serveru"),
	hops = newInfoRow(7, "Přechody"),
}

-- Karta 3: NASTAVENÍ
local settingsCard = newCard("SettingsCard", 3, "NASTAVENÍ")
local dwellRow = newFrame({ name = "DwellRow", parent = settingsCard, size = UDim2.new(1, 0, 0, 38), transparency = 1, order = 1 })
newLabel({ name = "Label", parent = dwellRow, text = "Doba v serveru", size = UDim2.new(1, -144, 0, 20), textSize = 14, font = FONT.medium })
newLabel({
	name = "Hint",
	parent = dwellRow,
	text = "před dalším přechodem",
	position = UDim2.fromOffset(0, 20),
	size = UDim2.new(1, -144, 0, 16),
	textSize = 12,
	color = THEME.muted,
	truncate = true,
})
local Rejoiner -- dopředná deklarace, tabulka se vytvoří v sekci 9
UI.dwellStepper = newStepper(dwellRow, function(direction)
	local value = Logic.stepDwell(Settings.dwellSeconds, direction, CONFIG.minDwell, CONFIG.maxDwell)
	if value == Settings.dwellSeconds then
		return
	end
	Settings.dwellSeconds = value
	UI.dwellStepper.setText(Logic.formatDwell(value))
	markDirty()
	-- Běžící odpočet v serveru se přepočítá podle nové doby.
	if Rejoiner and Rejoiner.dwellAnchor then
		Rejoiner.nextAttemptAt = Rejoiner.dwellAnchor + value
	end
end)

newLabel({ name = "ModeLabel", parent = settingsCard, text = "Výběr serveru", order = 2, size = UDim2.new(1, 0, 0, 18), textSize = 14, font = FONT.medium })
UI.modeSegmented = newSegmented(settingsCard, 3, {
	{ key = "random", label = "Náhodně" },
	{ key = "fuller", label = "Plnější" },
	{ key = "emptier", label = "Prázdnější" },
}, Settings.serverMode, function(key, label)
	Settings.serverMode = key
	Settings.serverCache = nil -- jiný režim = jinak seřazený seznam
	markDirty()
	log("info", "Výběr serveru: " .. label)
end)

local reloadRow = newFrame({ name = "ReloadRow", parent = settingsCard, size = UDim2.new(1, 0, 0, 42), transparency = 1, order = 4 })
newLabel({ name = "Title", parent = reloadRow, text = "Spustit znovu po teleportu", size = UDim2.new(1, -70, 0, 20), textSize = 14, font = FONT.medium })
newLabel({
	name = "Hint",
	parent = reloadRow,
	text = "CarTHub se v novém serveru otevře sám",
	position = UDim2.fromOffset(0, 21),
	size = UDim2.new(1, -70, 0, 16),
	textSize = 12,
	color = THEME.muted,
	truncate = true,
})
local refreshNotes -- dopředná deklarace
UI.reloadToggle = newToggle(reloadRow, Settings.autoReload and Exec.queueOnTeleport ~= nil, function(wanted)
	Settings.autoReload = wanted
	UI.reloadToggle.set(wanted, true)
	saveSettingsNow()
	log("info", wanted and "Spuštění po teleportu zapnuto" or "Spuštění po teleportu vypnuto")
	refreshNotes()
end)
UI.reloadToggle.setEnabled(Exec.queueOnTeleport ~= nil)

UI.capsLabel = newLabel({
	name = "Capabilities",
	parent = settingsCard,
	order = 5,
	size = UDim2.new(1, 0, 0, 0),
	autoY = true,
	wrap = true,
	rich = true,
	textSize = 12,
	color = THEME.muted,
})
UI.notesLabel = newLabel({
	name = "Notes",
	parent = settingsCard,
	order = 6,
	size = UDim2.new(1, 0, 0, 0),
	autoY = true,
	wrap = true,
	textSize = 12,
	color = THEME.warn,
	yAlign = Enum.TextYAlignment.Top,
})

-- Karta 4: UDÁLOSTI
local logCard = newCard("LogCard", 4, "UDÁLOSTI")
for i = 1, CONFIG.logLines do
	Log.labels[i] = newLabel({
		name = "Line" .. i,
		parent = logCard,
		order = i,
		size = UDim2.new(1, 0, 0, 0),
		autoY = true,
		wrap = true,
		rich = true,
		textSize = 12,
		font = FONT.mono,
		color = THEME.muted,
		yAlign = Enum.TextYAlignment.Top,
	})
end
Log.render()

-- Patička: ukončení skriptu + verze
local footer = newFrame({ name = "Footer", parent = body, size = UDim2.new(1, 0, 0, 36), transparency = 1, order = 5 })
UI.unloadButton = newButton({
	name = "Unload",
	parent = footer,
	text = "Ukončit CarTHub",
	size = UDim2.new(0, 156, 1, 0),
	textColor = THEME.bad,
	textSize = 13,
})
addCorner(UI.unloadButton, UDim.new(0, 10))
addStroke(UI.unloadButton, THEME.stroke, 1, 0)
bindFeedback(UI.unloadButton, UI.unloadButton, THEME.panelHi, THEME.panelHover, THEME.panelPress)
newLabel({
	name = "Version",
	parent = footer,
	text = UserInputService.KeyboardEnabled and ("v" .. VERSION .. "  ·  RightShift skryje okno") or ("v" .. VERSION),
	size = UDim2.new(1, -166, 1, 0),
	position = UDim2.new(1, 0, 0, 0),
	anchor = Vector2.new(1, 0),
	textSize = 11,
	color = THEME.faint,
	xAlign = Enum.TextXAlignment.Right,
	truncate = true,
})

-- Plovoucí tlačítko pro znovuotevření (dá se přetáhnout, ťuknutí otevře okno)
local FAB_SIZE = 54
local fab = newButton({
	name = "Fab",
	parent = screenGui,
	size = UDim2.fromOffset(FAB_SIZE, FAB_SIZE),
	anchor = Vector2.new(0.5, 0.5),
	color = THEME.gradientHover,
})
fab.Visible = false
addCorner(fab, UDim.new(1, 0))
addGradient(fab, THEME.accentA, THEME.accentB, 45)
addStroke(fab, THEME.white, 1.5, 0.55)
newLabel({
	name = "Glyph",
	parent = fab,
	text = "C",
	size = UDim2.new(1, 0, 1, 0),
	font = FONT.heavy,
	textSize = 24,
	color = THEME.white,
	xAlign = Enum.TextXAlignment.Center,
})
UI.fabDot = newFrame({
	name = "StatusDot",
	parent = fab,
	size = UDim2.fromOffset(14, 14),
	position = UDim2.new(1, -1, 0, 1),
	anchor = Vector2.new(1, 0),
	color = THEME.off,
})
addCorner(UI.fabDot, UDim.new(1, 0))
addStroke(UI.fabDot, THEME.bg, 2, 0)
local fabScale = Instance.new("UIScale")
fabScale.Parent = fab

-- Vložení GUI: gethui() executoru → CoreGui → PlayerGui
local function mountGui()
	if Exec.gethui then
		local ok, hui = pcall(Exec.gethui)
		if ok and typeof(hui) == "Instance" then
			local okParent = pcall(function()
				screenGui.Parent = hui
			end)
			if okParent and screenGui.Parent == hui then
				return "gethui"
			end
		end
	end
	local okCore = pcall(function()
		screenGui.Parent = game:GetService("CoreGui")
	end)
	if okCore and screenGui.Parent ~= nil then
		return "CoreGui"
	end
	screenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")
	return "PlayerGui"
end
UI.mountedIn = mountGui()

--------------------------------------------------------------------------------
-- 8) Rozložení, posouvání, otevření/zavření
--------------------------------------------------------------------------------
local Layout = { scale = 1, height = CONFIG.baseHeight, fabScale = 1, animating = false }

local function clampMainOffset(x, y)
	local screen = screenGui.AbsoluteSize
	local w = CONFIG.baseWidth * Layout.scale
	local h = Layout.height * Layout.scale
	local maxX = math.max(0, math.floor((screen.X - w) / 2))
	local maxY = math.max(0, math.floor((screen.Y - h) / 2))
	return Logic.clamp(math.floor(x), -maxX, maxX), Logic.clamp(math.floor(y), -maxY, maxY)
end

local function clampFab(x, y)
	local screen = screenGui.AbsoluteSize
	local half = math.ceil(FAB_SIZE / 2 * Layout.fabScale) + 4
	return Logic.clamp(math.floor(x), half, math.max(half, screen.X - half)),
		Logic.clamp(math.floor(y), half, math.max(half, screen.Y - half))
end

-- Měřítko podle velikosti obrazovky: telefon na šířku ~0,8, PC 1,0. Výška okna
-- se zkrátí, obsah se pak dá rolovat.
local function applyLayout()
	local screen = screenGui.AbsoluteSize
	if screen.X < 50 or screen.Y < 50 then
		return
	end
	local scale = Logic.clamp(math.min(screen.X / 460, screen.Y / 400), 0.78, 1)
	Layout.scale = scale
	Layout.height = Logic.clamp(math.floor((screen.Y - 16) / scale), 260, CONFIG.baseHeight)
	Layout.fabScale = Logic.clamp(scale, 0.85, 1)
	main.Size = UDim2.fromOffset(CONFIG.baseWidth, Layout.height)
	if not Layout.animating then
		mainScale.Scale = scale
	end
	fabScale.Scale = Layout.fabScale
	local x, y = clampMainOffset(Settings.window.x, Settings.window.y)
	main.Position = UDim2.new(0.5, x, 0.5, y)
	local fx, fy = 44, math.floor(screen.Y * 0.4)
	if Settings.fab.placed then
		fx, fy = Settings.fab.x, Settings.fab.y
	end
	fx, fy = clampFab(fx, fy)
	fab.Position = UDim2.fromOffset(fx, fy)
end

-- Tažení myší i prstem. Pohyb pod 6 px se bere jako ťuknutí (onTap).
local function makeDraggable(handle, getStart, apply, onRelease, onTap)
	local drag = nil
	connect(handle.InputBegan, function(input)
		if drag and drag.input.UserInputState ~= Enum.UserInputState.End then
			return
		end
		local inputType = input.UserInputType
		if inputType == Enum.UserInputType.MouseButton1 or inputType == Enum.UserInputType.Touch then
			local startX, startY = getStart()
			drag = {
				input = input,
				pointerX = input.Position.X,
				pointerY = input.Position.Y,
				startX = startX,
				startY = startY,
				moved = false,
			}
		end
	end)
	connect(UserInputService.InputChanged, function(input)
		if not drag then
			return
		end
		local followsMouse = drag.input.UserInputType == Enum.UserInputType.MouseButton1
			and input.UserInputType == Enum.UserInputType.MouseMovement
		if input ~= drag.input and not followsMouse then
			return
		end
		local dx = input.Position.X - drag.pointerX
		local dy = input.Position.Y - drag.pointerY
		if not drag.moved and math.abs(dx) + math.abs(dy) < 6 then
			return
		end
		drag.moved = true
		apply(drag.startX + dx, drag.startY + dy)
	end)
	connect(UserInputService.InputEnded, function(input)
		if not drag then
			return
		end
		local sameMouse = drag.input.UserInputType == Enum.UserInputType.MouseButton1
			and input.UserInputType == Enum.UserInputType.MouseButton1
		if input ~= drag.input and not sameMouse then
			return
		end
		local moved = drag.moved
		drag = nil
		if moved then
			if onRelease then
				onRelease()
			end
		elseif onTap then
			onTap()
		end
	end)
end

setWindowOpen = function(open, animate)
	Settings.window.open = open
	markDirty()
	if open then
		fab.Visible = false
		main.Visible = true
		if animate then
			Layout.animating = true
			mainScale.Scale = Layout.scale * 0.9
			local opening = tween(mainScale, 0.22, { Scale = Layout.scale }, Enum.EasingStyle.Back)
			opening.Completed:Once(function(playbackState)
				Layout.animating = false
				if playbackState == Enum.PlaybackState.Completed then
					mainScale.Scale = Layout.scale
				end
			end)
		else
			mainScale.Scale = Layout.scale
		end
	else
		fab.Visible = true
		if animate then
			Layout.animating = true
			local closing = tween(mainScale, 0.14, { Scale = Layout.scale * 0.88 }, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
			closing.Completed:Once(function(playbackState)
				if playbackState ~= Enum.PlaybackState.Completed then
					return
				end
				Layout.animating = false
				if not Settings.window.open then
					main.Visible = false
					mainScale.Scale = Layout.scale
				end
			end)
			fabScale.Scale = Layout.fabScale * 0.6
			tween(fabScale, 0.22, { Scale = Layout.fabScale }, Enum.EasingStyle.Back)
		else
			main.Visible = false
		end
	end
end

makeDraggable(titleBar, function()
	return main.Position.X.Offset, main.Position.Y.Offset
end, function(x, y)
	local cx, cy = clampMainOffset(x, y)
	Settings.window.x, Settings.window.y = cx, cy
	main.Position = UDim2.new(0.5, cx, 0.5, cy)
end, markDirty, nil)

makeDraggable(fab, function()
	return fab.Position.X.Offset, fab.Position.Y.Offset
end, function(x, y)
	local cx, cy = clampFab(x, y)
	fab.Position = UDim2.fromOffset(cx, cy)
	Settings.fab.x, Settings.fab.y, Settings.fab.placed = cx, cy, true
end, markDirty, function()
	setWindowOpen(true, true)
end)

connect(closeButton.Activated, function()
	setWindowOpen(false, true)
end)

if UserInputService.KeyboardEnabled then
	connect(UserInputService.InputBegan, function(input, gameProcessed)
		if not gameProcessed and input.KeyCode == Enum.KeyCode.RightShift then
			setWindowOpen(not Settings.window.open, true)
		end
	end)
end

--------------------------------------------------------------------------------
-- 9) Stav: tečka, text, informace o připojení
--------------------------------------------------------------------------------
local PHASES = {
	off = { color = THEME.off, pulse = false },
	waiting = { color = THEME.accentA, pulse = false },
	fetching = { color = THEME.warn, pulse = true },
	teleporting = { color = THEME.accentB, pulse = true },
	backoff = { color = THEME.warn, pulse = false },
	blocked = { color = THEME.bad, pulse = false },
	stopped = { color = THEME.bad, pulse = false },
	failed = { color = THEME.bad, pulse = false },
	ok = { color = THEME.good, pulse = false },
}
local Status = { phase = nil, text = nil, pulse = nil }

-- Tečka pulzuje jen během skutečné operace (stahování seznamu, teleport).
local function setStatus(phase, text)
	if phase ~= Status.phase then
		Status.phase = phase
		local style = PHASES[phase] or PHASES.off
		tween(UI.statusDot, 0.2, { BackgroundColor3 = style.color })
		tween(UI.fabDot, 0.2, { BackgroundColor3 = style.color })
		if Status.pulse then
			Status.pulse:Cancel()
			Status.pulse = nil
		end
		UI.statusDot.BackgroundTransparency = 0
		if style.pulse then
			local info = TweenInfo.new(0.55, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true)
			Status.pulse = TweenService:Create(UI.statusDot, info, { BackgroundTransparency = 0.7 })
			Status.pulse:Play()
		end
	end
	if text ~= Status.text then
		Status.text = text
		UI.statusText.Text = text
	end
end

local IS_TARGET_GAME = game.PlaceId == TARGET_GAME.placeId

local function serverKind()
	local okId, privateId = pcall(function()
		return game.PrivateServerId
	end)
	if not okId or type(privateId) ~= "string" or privateId == "" then
		return "veřejný", false
	end
	local okOwner, ownerId = pcall(function()
		return game.PrivateServerOwnerId
	end)
	if okOwner and ownerId ~= 0 then
		return "soukromý (VIP)", true
	end
	return "rezervovaný", true
end

local function refreshInfo()
	local info = UI.info
	if IS_TARGET_GAME then
		info.game.Text = '<font color="#22C55E">' .. TARGET_GAME.name .. "</font>"
	else
		info.game.Text = string.format('<font color="#F59E0B">jiná hra (%d)</font>', game.PlaceId)
	end
	info.server.Text = Logic.shortId(game.JobId) .. "…"
	info.serverType.Text = (serverKind())
	info.players.Text = string.format("%d / %d", #Players:GetPlayers(), Players.MaxPlayers)
	local okPing, ping = pcall(function()
		return LocalPlayer:GetNetworkPing()
	end)
	if okPing and Logic.isNumber(ping) then
		info.ping.Text = string.format("%d ms", math.floor(ping * 1000 + 0.5))
	else
		info.ping.Text = "nezjištěno"
	end
	info.uptime.Text = Logic.formatClock(time())
	info.hops.Text = string.format("potvrzené %d · chyby %d", Settings.stats.confirmed, Settings.stats.failed)
end

local function yesNo(flag)
	if flag then
		return '<font color="#22C55E">ano</font>'
	end
	return '<font color="#F87171">ne</font>'
end

local function refreshCapabilities()
	UI.capsLabel.Text = "Executor – HTTP: "
		.. yesNo(Exec.hasHttp)
		.. "  ·  soubory: "
		.. yesNo(Store.available)
		.. "  ·  fronta po teleportu: "
		.. yesNo(Exec.queueOnTeleport ~= nil)
end

refreshNotes = function()
	local notes = {}
	if not Exec.hasHttp then
		notes[#notes + 1] = "• Bez HTTP nejde stáhnout seznam serverů – server vybere Roblox (může to být i ten stejný)."
	end
	if not Exec.queueOnTeleport then
		notes[#notes + 1] = "• Executor nemá queue_on_teleport – po přechodu spusť CarTHub znovu, nebo ho dej do auto-execute složky executoru."
	end
	if not Store.available then
		notes[#notes + 1] = "• Executor nemá writefile/readfile – nastavení se v zařízení neuloží."
	elseif Store.problem then
		notes[#notes + 1] = "• Úložiště: " .. Store.problem
	end
	if not IS_TARGET_GAME then
		notes[#notes + 1] = "• Nejsi ve Steal a Brainrot – přechody poběží v aktuální hře."
	end
	local _, isPrivate = serverKind()
	if isPrivate then
		notes[#notes + 1] = "• Jsi v soukromém/rezervovaném serveru – Rejoin sem nemusí projít, přechod vede do veřejných serverů."
	end
	if Exec.queueOnTeleport and not Settings.autoReload then
		notes[#notes + 1] = "• Spuštění po teleportu je vypnuté – v novém serveru se CarTHub sám neotevře."
	end
	UI.notesLabel.Text = table.concat(notes, "\n")
	UI.notesLabel.Visible = #notes > 0
end

--------------------------------------------------------------------------------
-- 10) Server Rejoiner: výběr serveru, teleport, chyby, ochrany
--------------------------------------------------------------------------------
local rng = Random.new()
local function randomInt(n)
	if n <= 1 then
		return 1
	end
	return rng:NextInteger(1, n)
end

Rejoiner = {
	busy = false,
	manualRequest = nil,
	nextAttemptAt = 0,
	dwellAnchor = nil,
	consecutiveFailures = 0,
	waitPhase = "waiting",
	waitPrefix = nil,
	waitVerb = "Další přechod za",
	apiCooldownUntil = 0,
}

local Watch = { active = false, failure = nil, state = nil, stateAt = 0, label = "", lastQueueAt = -1000 }

local TELEPORT_STATE_TEXT = {
	RequestedFromServer = "požadavek ze serveru",
	Started = "teleport zahájen",
	WaitingForServer = "čekám na cílový server",
	InProgress = "připojuji se",
	Failed = "teleport selhal",
}

function UI.refreshButtons()
	local transparency = Rejoiner.busy and 0.55 or 0
	UI.hopLabel.TextTransparency = transparency
	UI.rejoinButton.TextTransparency = transparency
end
bindFeedback(UI.hopButton, hopFill, THEME.gradientIdle, THEME.gradientHover, THEME.gradientPress, function()
	return not Rejoiner.busy
end)
bindFeedback(UI.rejoinButton, UI.rejoinButton, THEME.panelHi, THEME.panelHover, THEME.panelPress, function()
	return not Rejoiner.busy
end)

local function scheduleNext(delaySeconds, phase, prefix, verb)
	Rejoiner.nextAttemptAt = os.clock() + delaySeconds
	Rejoiner.dwellAnchor = nil
	Rejoiner.waitPhase = phase or "waiting"
	Rejoiner.waitPrefix = prefix
	Rejoiner.waitVerb = verb or "další pokus za"
end

local function scheduleDwell(prefix, phase)
	scheduleNext(Settings.dwellSeconds, phase or "waiting", prefix, prefix and "další přechod za" or "Další přechod za")
	Rejoiner.dwellAnchor = os.clock()
end

-- HTTP přes executor: request() (vrací i stavový kód), jinak game:HttpGet.
local function httpGet(url)
	local requestError = nil
	if Exec.request then
		local ok, response = pcall(Exec.request, { Url = url, Method = "GET", Headers = { Accept = "application/json" } })
		if ok and type(response) == "table" then
			local code = tonumber(response.StatusCode)
			if code and (code < 200 or code >= 300) then
				return nil, code, "Roblox API odpovědělo HTTP " .. tostring(code)
			end
			if type(response.Body) == "string" and response.Body ~= "" then
				return response.Body, code, nil
			end
			requestError = "prázdná odpověď"
		else
			requestError = ok and "neplatná odpověď executoru" or tostring(response)
		end
	end
	if Exec.hasHttpGet then
		local ok, bodyText = pcall(function()
			return game:HttpGet(url)
		end)
		if ok and type(bodyText) == "string" and bodyText ~= "" then
			return bodyText, nil, nil
		end
		return nil, nil, "HttpGet selhal: " .. tostring(bodyText)
	end
	return nil, nil, "HTTP požadavek selhal: " .. tostring(requestError)
end

local function fetchServerPage(order, cursor)
	local url = string.format(CONFIG.serversUrl, game.PlaceId, order)
	if cursor then
		url = url .. "&cursor=" .. HttpService:UrlEncode(cursor)
	end
	local bodyText, code, httpError = httpGet(url)
	if not bodyText then
		return nil, nil, httpError, code
	end
	local decoded = decodeJson(bodyText)
	if decoded == nil then
		return nil, nil, "Roblox API vrátilo neplatný JSON", code
	end
	local list, nextCursor, parseError = Logic.parseServerPage(decoded)
	if not list then
		if parseError and string.find(parseError, "TooManyRequests", 1, true) then
			code = 429
		end
		return nil, nil, parseError, code
	end
	return list, nextCursor, nil, code
end

-- Najde vhodný jiný server. Vrací server, nebo nil + důvod (pak vybere Roblox).
local function findServer()
	if not Exec.hasHttp then
		return nil, "executor neumí HTTP"
	end
	local mode = Settings.serverMode
	local order = Logic.sortOrderFor(mode)
	local visited = Logic.visitedSet(Settings.visited)
	local current = game.JobId
	local cursor = nil
	local cache = Settings.serverCache
	if cache and cache.order == order and os.time() - cache.t < CONFIG.serverCacheTTL then
		local pick = Logic.pickServer(cache.list, current, visited, mode, randomInt, CONFIG.topPick)
		if pick then
			return pick, nil
		end
		cursor = cache.cursor
	end
	if os.clock() < Rejoiner.apiCooldownUntil then
		return nil, "Roblox API dočasně omezilo dotazy (429)"
	end
	for page = 1, CONFIG.maxPagesPerAttempt do
		setStatus("fetching", string.format("Načítám seznam serverů z Roblox API (strana %d)…", page))
		local list, nextCursor, fetchError, code = fetchServerPage(order, cursor)
		if not list then
			if code == 429 then
				Rejoiner.apiCooldownUntil = os.clock() + CONFIG.apiCooldown
			end
			if cursor then
				Settings.serverCache = nil
			end
			return nil, "seznam serverů: " .. tostring(fetchError)
		end
		Settings.serverCache = { t = os.time(), order = order, list = list, cursor = nextCursor }
		markDirty()
		local pick = Logic.pickServer(list, current, visited, mode, randomInt, CONFIG.topPick)
		if pick then
			return pick, nil
		end
		if not nextCursor or not isAlive() then
			break
		end
		cursor = nextCursor
		task.wait(1) -- šetrně k Roblox API
	end
	return nil, "v seznamu není vhodný volný server"
end

-- Kód do fronty po teleportu (queue_on_teleport): soubor s jádrem, nebo vložené jádro.
local function queueReload()
	if not Settings.autoReload or not Exec.queueOnTeleport then
		return false
	end
	if os.clock() - Watch.lastQueueAt < 5 then
		return true
	end
	local payload = nil
	if Store.coreSaved then
		payload = Logic.buildFileLoader(Store.corePath)
	elseif SELF_SOURCE then
		local carried = nil
		if not Store.available then
			local ok, encoded = pcall(function()
				return HttpService:JSONEncode(Settings)
			end)
			if ok then
				carried = encoded
			end
		end
		payload = Logic.buildEmbeddedLoader(SELF_SOURCE, carried)
	end
	if not payload then
		log("warn", "Chybí zdroj CarTHubu pro frontu – po teleportu ho spusť znovu")
		return false
	end
	local ok, queueError = pcall(Exec.queueOnTeleport, payload)
	if not ok then
		log("warn", "queue_on_teleport selhal: " .. tostring(queueError))
		return false
	end
	Watch.lastQueueAt = os.clock()
	return true
end

-- Teleport. Vrací se jen při neúspěchu: při úspěchu klient server opustí a tento
-- běh skriptu končí (pokračuje nová kopie z fronty v novém serveru).
local function attemptTeleport(targetJobId, label)
	Watch.active = true
	Watch.failure = nil
	Watch.state = nil
	Watch.label = label
	queueReload()
	setStatus("teleporting", label .. " · odesílám požadavek Robloxu")
	local started = os.clock()
	local okCall, callError = pcall(function()
		if targetJobId then
			TeleportService:TeleportToPlaceInstance(game.PlaceId, targetJobId, LocalPlayer)
		else
			TeleportService:Teleport(game.PlaceId, LocalPlayer)
		end
	end)
	if not okCall then
		Watch.active = false
		return false, "Roblox odmítl teleport: " .. tostring(callError), nil
	end
	while isAlive() do
		local failure = Watch.failure
		if failure then
			Watch.active = false
			local text = Logic.describeTeleportResult(failure.result).text
			if failure.message ~= "" then
				text = text .. " (" .. failure.message .. ")"
			end
			return false, text, failure.result
		end
		local elapsed = os.clock() - started
		if Watch.state == "Failed" and os.clock() - Watch.stateAt > 2 then
			Watch.active = false
			return false, "Roblox ohlásil neúspěšný teleport", "Failure"
		end
		if Watch.state == nil and elapsed > CONFIG.teleportNoResponse then
			Watch.active = false
			return false, string.format("Roblox na teleport nereagoval do %d s", CONFIG.teleportNoResponse), nil
		end
		if elapsed > CONFIG.teleportHardTimeout then
			Watch.active = false
			return false, string.format("teleport se nedokončil do %d s", CONFIG.teleportHardTimeout), nil
		end
		task.wait(0.2)
	end
	Watch.active = false
	return false, "CarTHub byl ukončen", nil
end

connect(TeleportService.TeleportInitFailed, function(player, result, message)
	if player ~= LocalPlayer then
		return
	end
	local name = (typeof(result) == "EnumItem") and result.Name or tostring(result)
	if Watch.active then
		Watch.failure = { result = name, message = tostring(message or "") }
	else
		log("warn", "Teleport mimo CarTHub selhal: " .. name)
	end
end)

connect(LocalPlayer.OnTeleport, function(state)
	local name = (typeof(state) == "EnumItem") and state.Name or tostring(state)
	Watch.state = name
	Watch.stateAt = os.clock()
	if name == "Started" or name == "RequestedFromServer" then
		queueReload() -- i pro teleporty, které spustila hra sama
	end
	if Watch.active then
		setStatus("teleporting", Watch.label .. " · Roblox: " .. (TELEPORT_STATE_TEXT[name] or name))
	end
end)

local function handleFailure(message, resultName)
	local info = resultName and Logic.describeTeleportResult(resultName) or nil
	if not info or info.counts then
		Rejoiner.consecutiveFailures = Rejoiner.consecutiveFailures + 1
		Settings.stats.failed = Settings.stats.failed + 1
		markDirty()
	end
	log("error", message)
	if not Settings.rejoinerEnabled then
		setStatus("failed", "Nepovedlo se: " .. message)
		return
	end
	if Rejoiner.consecutiveFailures >= CONFIG.maxConsecutiveFailures then
		setRejoinerEnabled(false, true)
		setStatus(
			"stopped",
			string.format("Zastaveno po %d neúspěších za sebou. Poslední: %s", Rejoiner.consecutiveFailures, message)
		)
		log("error", "Server Rejoiner se vypnul kvůli opakovaným chybám")
		return
	end
	local delay = (info and info.retryAfter)
		or Logic.backoffSeconds(Rejoiner.consecutiveFailures, CONFIG.backoffBase, CONFIG.backoffMax, rng:NextNumber())
	scheduleNext(
		delay,
		"backoff",
		string.format("Nepovedlo se: %s (%d/%d)", message, Rejoiner.consecutiveFailures, CONFIG.maxConsecutiveFailures),
		"další pokus za"
	)
end

-- kind: "auto" (z přepínače), "hop" (tlačítko Přejít teď), "rejoin" (stejný server)
local function runHop(kind)
	if Rejoiner.busy then
		return
	end
	Rejoiner.busy = true
	UI.refreshButtons()

	-- Ochrana proti rychlému opakování (počítá i pokusy z předchozích serverů).
	local now = os.time()
	Settings.hopLog = Logic.pruneTimestamps(Settings.hopLog, now, CONFIG.rateWindow)
	local wait = math.max(
		Logic.rateLimitWait(Settings.hopLog, now, CONFIG.rateWindow, CONFIG.maxAttemptsPerWindow),
		Logic.spacingWait(Settings.hopLog, now, CONFIG.minSpacing)
	)
	if wait > 0 then
		Rejoiner.busy = false
		UI.refreshButtons()
		local reason = string.format(
			"Ochrana: max. %d pokusů za %d min a %d s mezi pokusy",
			CONFIG.maxAttemptsPerWindow,
			math.floor(CONFIG.rateWindow / 60),
			CONFIG.minSpacing
		)
		if kind == "auto" then
			scheduleNext(wait, "blocked", reason, "další pokus za")
		else
			setStatus("blocked", reason .. " – zkus to za " .. Logic.formatClock(wait))
		end
		return
	end

	local targetId, label, pendingKind
	if kind == "rejoin" then
		targetId = game.JobId
		label = "Rejoin do serveru " .. Logic.shortId(targetId)
		pendingKind = "rejoin"
	else
		local server, reason = findServer()
		if not isAlive() then
			return
		end
		if server then
			targetId = server.id
			label = string.format("Přechod do serveru %s (%d/%d)", Logic.shortId(server.id), server.playing, server.maxPlayers)
			pendingKind = "hop"
		else
			targetId = nil
			label = "Přechod přes Roblox matchmaking"
			pendingKind = "matchmaking"
			log("warn", reason .. " – server vybere Roblox (může to být i stejný)")
		end
	end

	-- Zápis ještě před teleportem: nový server podle něj ověří, kam ses dostal.
	local stamp = os.time()
	Settings.hopLog[#Settings.hopLog + 1] = stamp
	if targetId and pendingKind == "hop" then
		Settings.visited = Logic.addVisited(Settings.visited, targetId, stamp, CONFIG.visitedTTL, CONFIG.maxVisited)
	end
	Settings.pendingHop = { from = game.JobId, to = targetId or "", t = stamp, kind = pendingKind }
	saveSettingsNow()
	log("info", label)

	local _, message, resultName = attemptTeleport(targetId, label)
	-- Sem se dostaneme jen při neúspěchu.
	Settings.pendingHop = nil
	markDirty()
	Rejoiner.busy = false
	if not isAlive() then
		return
	end
	UI.refreshButtons()
	handleFailure(message, resultName)
end

local function workerStep()
	if Rejoiner.busy then
		return
	end
	local manual = Rejoiner.manualRequest
	if manual then
		Rejoiner.manualRequest = nil
		runHop(manual)
		return
	end
	if not Settings.rejoinerEnabled then
		local phase = Status.phase
		if phase == nil or phase == "waiting" or phase == "backoff" or phase == "blocked" then
			setStatus("off", "Vypnuto – zapni přepínač nahoře")
		end
		return
	end
	local remaining = Rejoiner.nextAttemptAt - os.clock()
	if remaining > 0 then
		local countdown = Logic.formatClock(math.ceil(remaining))
		if Rejoiner.waitPrefix then
			setStatus(Rejoiner.waitPhase, Rejoiner.waitPrefix .. " · " .. Rejoiner.waitVerb .. " " .. countdown)
		else
			setStatus(Rejoiner.waitPhase, Rejoiner.waitVerb .. " " .. countdown)
		end
		return
	end
	Rejoiner.waitPrefix = nil
	Rejoiner.waitPhase = "waiting"
	runHop("auto")
end

setRejoinerEnabled = function(enabled, silent)
	Settings.rejoinerEnabled = enabled
	saveSettingsNow()
	UI.rejoinToggle.set(enabled, true)
	if silent then
		return
	end
	if enabled then
		Rejoiner.consecutiveFailures = 0
		scheduleNext(CONFIG.enableGrace, "waiting", nil, "První přechod za")
		log("info", "Server Rejoiner zapnut")
	else
		Rejoiner.waitPrefix = nil
		log("info", "Server Rejoiner vypnut")
		if Watch.active then
			setStatus("teleporting", "Vypnuto – už odeslaný teleport Roblox dokončí")
		else
			setStatus("off", "Vypnuto")
		end
	end
end

connect(UI.hopButton.Activated, function()
	if not Rejoiner.busy then
		Rejoiner.manualRequest = "hop"
	end
end)
connect(UI.rejoinButton.Activated, function()
	if not Rejoiner.busy then
		Rejoiner.manualRequest = "rejoin"
	end
end)

-- Ukončení: 2× ťuknout do 3 s (ochrana proti omylu)
local unloadArmedUntil = 0
connect(UI.unloadButton.Activated, function()
	if os.clock() < unloadArmedUntil then
		unload("ukončeno uživatelem", false)
		return
	end
	unloadArmedUntil = os.clock() + 3
	UI.unloadButton.Text = "Opravdu? Klepni znovu"
	task.delay(3.1, function()
		if isAlive() and os.clock() >= unloadArmedUntil then
			UI.unloadButton.Text = "Ukončit CarTHub"
		end
	end)
end)

unload = function(reason, keepRejoiner)
	if not Controller.alive then
		return
	end
	Controller.alive = false
	if not keepRejoiner then
		Settings.rejoinerEnabled = false
	end
	pcall(saveSettingsNow)
	if Status.pulse then
		pcall(function()
			Status.pulse:Cancel()
		end)
	end
	for _, connection in ipairs(connections) do
		pcall(function()
			connection:Disconnect()
		end)
	end
	connections = {}
	if Env.__CarTHub == Controller then
		Env.__CarTHub = nil
	end
	pcall(function()
		screenGui:Destroy()
	end)
	print("[CarTHub] ukončeno: " .. tostring(reason))
end
Controller.unload = unload
connect(screenGui.Destroying, function()
	unload("GUI bylo odstraněno", true)
end)

--------------------------------------------------------------------------------
-- 11) Start
--------------------------------------------------------------------------------
-- Ověření výsledku minulého přechodu: skutečné porovnání JobId, žádná simulace.
local function verifyArrival()
	local pending = Settings.pendingHop
	if not pending then
		return nil
	end
	Settings.pendingHop = nil
	local current = game.JobId
	local fromId, nowId = Logic.shortId(pending.from), Logic.shortId(current)
	if pending.kind == "rejoin" then
		if current == pending.from then
			Settings.stats.confirmed = Settings.stats.confirmed + 1
			log("ok", "Rejoin potvrzen: znovu v serveru " .. nowId)
			return "Rejoin potvrzen (server " .. nowId .. ")"
		end
		log("warn", "Rejoin skončil v jiném serveru: " .. nowId)
		return "Rejoin skončil v jiném serveru (" .. nowId .. ")"
	end
	if current == pending.from then
		log("warn", "Pořád stejný server " .. nowId .. " – přechod se neprovedl")
		return "Pořád stejný server – přechod se neprovedl"
	end
	Settings.stats.confirmed = Settings.stats.confirmed + 1
	if pending.kind == "hop" and current ~= pending.to then
		log("warn", string.format("Roblox tě dal do %s místo vybraného %s", nowId, Logic.shortId(pending.to)))
		return "Přechod hotový: " .. fromId .. " » " .. nowId .. " (jiný než vybraný)"
	end
	log("ok", "Přechod potvrzen: " .. fromId .. " » " .. nowId)
	return "Přechod potvrzen: " .. fromId .. " » " .. nowId
end

applyLayout()
connect(screenGui:GetPropertyChangedSignal("AbsoluteSize"), applyLayout)
setWindowOpen(Settings.window.open, false)
UI.dwellStepper.setText(Logic.formatDwell(Settings.dwellSeconds))
saveCoreFile()

log(
	"info",
	string.format(
		"CarTHub %s spuštěn %s (GUI: %s)",
		VERSION,
		LAUNCH_MODE == "teleport" and "po teleportu" or "ručně",
		UI.mountedIn
	)
)
if Store.problem then
	log("warn", "Úložiště: " .. Store.problem)
end
if not Exec.queueOnTeleport then
	log("warn", "Executor nemá queue_on_teleport – po přechodu se CarTHub sám nespustí")
end

local arrival = verifyArrival()
Settings.visited = Logic.addVisited(Settings.visited, game.JobId, os.time(), CONFIG.visitedTTL, CONFIG.maxVisited)
saveSettingsNow()
refreshInfo()
refreshCapabilities()
refreshNotes()

if Settings.rejoinerEnabled then
	scheduleDwell(arrival, arrival and "ok" or "waiting")
	if not arrival then
		log("info", "Server Rejoiner je zapnutý – další přechod za " .. Logic.formatDwell(Settings.dwellSeconds))
	end
elseif arrival then
	setStatus("ok", arrival)
else
	setStatus("off", "Vypnuto – zapni přepínač nahoře")
end

-- Smyčka 1× za sekundu: stav připojení + uložení změn
task.spawn(function()
	while isAlive() do
		pcall(refreshInfo)
		if Store.dirty then
			saveSettingsNow()
		end
		task.wait(1)
	end
end)

-- Smyčka rejoineru 4× za sekundu (jen kontrola časů, žádná práce navíc)
task.spawn(function()
	while isAlive() do
		local ok, stepError = pcall(workerStep)
		if not ok then
			Rejoiner.busy = false
			log("error", "Vnitřní chyba: " .. tostring(stepError))
			scheduleNext(15, "backoff", "Vnitřní chyba", "další pokus za")
		end
		task.wait(0.25)
	end
end)
]==========]

local compile = loadstring
if type(compile) ~= "function" then
	warn("[CarTHub] Tento executor nemá loadstring – CarTHub nejde spustit.")
	return
end
local chunk, compileError = compile(CARTHUB_SOURCE, "=CarTHub")
if not chunk then
	warn("[CarTHub] Chyba při načítání: " .. tostring(compileError))
	return
end
local ok, runError = pcall(chunk, CARTHUB_SOURCE, "manual")
if not ok then
	warn("[CarTHub] Chyba při spuštění: " .. tostring(runError))
end
