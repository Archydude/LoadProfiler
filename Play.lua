-- Load Profiler: how much each addon costs while you play.
-- The game's addon profiler keeps running counts per addon since the game
-- started: frames where the addon took over 1, 5, 10 ... ms. A recording reads
-- them when it starts and keeps the difference, leaving loading screens out.
-- The profiler also has each addon's average over its last 60 frames; adding
-- that up every 60 frames gives the addon's total time, and so its average per
-- frame, over the recording.
--
-- Recordings: one per play session (login or /reload until logout or the next
-- /reload) and one per boss fight. Rows are { n = addon name, ms = average ms
-- per frame, o = frame counts per threshold, b = true for Blizzard modules }.

local ADDON_NAME, ns = ...

local Play = {}
ns.Play = Play

local Profiler = C_AddOnProfiler
local Metric = Enum and Enum.AddOnProfilerMetric
local isSecret = issecretvalue
local floor = math.floor
local type = type
local GetTime = GetTime
local wipe = wipe

local getOverall = Profiler and Profiler.GetOverallMetric
local getApp = Profiler and Profiler.GetApplicationMetric
local getAddOn = Profiler and Profiler.GetAddOnMetric
local recentMetric = Metric and Metric.RecentAverageTime

local RECENT_FRAMES = 60   -- frames in the profiler's recent average
local MAX_SESSIONS = 10    -- play sessions kept in the history
local MAX_FIGHTS = 20      -- boss fights kept in the history
local MIN_SESSION_SECS = 60
local MIN_FIGHT_SECS = 10
local LOADING_FALLBACK = 15 -- seconds after login to start anyway if the loading screen never reports ending

-- The frame times the profiler counts, in ms, in the order of a row's o.
Play.THRESHOLDS = { 1, 5, 10, 50, 100, 500, 1000 }
local NUM_THRESHOLDS = #Play.THRESHOLDS
local COUNT_METRICS = Metric and {
	Metric.CountTimeOver1Ms, Metric.CountTimeOver5Ms, Metric.CountTimeOver10Ms, Metric.CountTimeOver50Ms,
	Metric.CountTimeOver100Ms, Metric.CountTimeOver500Ms, Metric.CountTimeOver1000Ms,
}

-- Keys for the totals: all addons together, and the whole game.
local ALL, APP = "\1all", "\1app"

-- One-time API probe results, populated in Play.Start to avoid per-call pcall overhead.
local canOverall, canApp, canAddOn = false, false, false
local overallCountMetrics = {}
local appCountMetrics = {}
local addOnCountMetrics = {}

-- Loaded addon lists, updated on Play.Start and ADDON_LOADED.
-- While Show Blizzard is off, only userAddons are polled.
local allAddons = {}
local userAddons = {}
local blizzAddons = {}
local activeAddons = userAddons
local known = {}     -- addon name -> true once seen
local isBlizz = {}   -- addon name -> true for Blizzard_* modules
local watchBlizz = false

local periods = {}          -- recordings in progress: play, and boss during a fight
local playPeriod            -- reusable play period table
local bossPeriod            -- reusable boss period table
local started = false
local running = false       -- false during loading screens
local frames = 0            -- frames since the last sample
local loadingEvents = false -- whether a loading screen has reported starting or ending

-- Why there's nothing to measure, or nil when the profiler works.
function Play.Problem()
	if not (Profiler and Profiler.GetAddOnMetric and COUNT_METRICS) then
		return "This version of the game doesn't measure addon performance."
	end
	if Profiler.IsEnabled and not Profiler.IsEnabled() then
		return "The game's addon performance measuring is turned off right now, so there's nothing to record."
	end
end

local function probeMetrics()
	canOverall = getOverall ~= nil and recentMetric ~= nil and (pcall(getOverall, recentMetric) and true or false)
	canApp = getApp ~= nil and recentMetric ~= nil and (pcall(getApp, recentMetric) and true or false)
	canAddOn = getAddOn ~= nil and recentMetric ~= nil and (pcall(getAddOn, ADDON_NAME, recentMetric) and true or false)
	for i = 1, NUM_THRESHOLDS do
		local m = COUNT_METRICS[i]
		if m then
			addOnCountMetrics[i] = (getAddOn and pcall(getAddOn, ADDON_NAME, m)) and m or false
			overallCountMetrics[i] = (getOverall and pcall(getOverall, m)) and m or false
			appCountMetrics[i] = (getApp and pcall(getApp, m)) and m or false
		else
			addOnCountMetrics[i] = false
			overallCountMetrics[i] = false
			appCountMetrics[i] = false
		end
	end
end

local function round3(x)
	return floor(x * 1000 + 0.5) / 1000
end

local function readCountsInto(dst, key, getter, metrics)
	for i = 1, NUM_THRESHOLDS do
		local val = 0
		local m = metrics[i]
		if m then
			local v
			if key then v = getter(key, m) else v = getter(m) end
			if (not isSecret or not isSecret(v)) and type(v) == "number" then val = v end
		end
		dst[i] = val
	end
end

local function initBase(p, key, getter, metrics, passKey)
	local base = p.base[key]
	if not base then
		base = { 0, 0, 0, 0, 0, 0, 0 }
		p.base[key] = base
	end
	readCountsInto(base, passKey and key or nil, getter, metrics)
	p.baseActive[key] = true
end

local function flushCounts(p, key, getter, metrics, passKey)
	if not p.baseActive[key] then return end
	local base = p.base[key]
	local acc = p.acc[key]
	if not acc then
		acc = { 0, 0, 0, 0, 0, 0, 0 }
		p.acc[key] = acc
	end
	local first = not p.accActive[key]
	if first then p.accActive[key] = true end
	for i = 1, NUM_THRESHOLDS do
		local cur = 0
		local m = metrics[i]
		if m then
			local v
			if passKey then v = getter(key, m) else v = getter(m) end
			if (not isSecret or not isSecret(v)) and type(v) == "number" then cur = v end
		end
		local diff = cur - base[i]
		if first then
			acc[i] = diff > 0 and diff or 0
		elseif diff > 0 then
			acc[i] = acc[i] + diff
		end
	end
	p.baseActive[key] = nil
end

-- A recording's counts so far for ALL or APP, as a fresh table for a snapshot.
local function snapshotGlobalCounts(p, key, getter, metrics)
	local acc = p.accActive[key] and p.acc[key] or nil
	local base = (p.stretching and p.baseActive[key]) and p.base[key] or nil
	local c = { 0, 0, 0, 0, 0, 0, 0 }
	for i = 1, NUM_THRESHOLDS do
		local sum = acc and acc[i] or 0
		if base then
			local m = metrics[i]
			if m then
				local v = getter(m)
				if (not isSecret or not isSecret(v)) and type(v) == "number" then
					local diff = v - base[i]
					if diff > 0 then sum = sum + diff end
				end
			end
		end
		c[i] = sum
	end
	return c
end

-- A recording's counts so far for one addon, or nil when it never took over 1 ms.
local function snapshotAddOnCounts(p, name)
	local acc = p.accActive[name] and p.acc[name] or nil
	local base = (p.stretching and p.baseActive[name]) and p.base[name] or nil
	local get = getAddOn
	local metrics = addOnCountMetrics

	local c1 = acc and acc[1] or 0
	if base then
		local m1 = metrics[1]
		if m1 then
			local v = get(name, m1)
			if (not isSecret or not isSecret(v)) and type(v) == "number" then
				local diff = v - base[1]
				if diff > 0 then c1 = c1 + diff end
			end
		end
	end
	if c1 <= 0 then return nil end

	local c = { c1, 0, 0, 0, 0, 0, 0 }
	for i = 2, NUM_THRESHOLDS do
		local sum = acc and acc[i] or 0
		if base then
			local m = metrics[i]
			if m then
				local v = get(name, m)
				if (not isSecret or not isSecret(v)) and type(v) == "number" then
					local diff = v - base[i]
					if diff > 0 then sum = sum + diff end
				end
			end
		end
		c[i] = sum
	end
	return c
end

local function startStretch(p)
	p.stretching = true
	p.stretchAt = GetTime()
	wipe(p.baseActive)
	initBase(p, ALL, getOverall, overallCountMetrics, false)
	initBase(p, APP, getApp, appCountMetrics, false)
	local list = activeAddons
	for i = 1, #list do
		initBase(p, list[i], getAddOn, addOnCountMetrics, true)
	end
end

local function endStretch(p)
	if not p.stretching then return end
	flushCounts(p, ALL, getOverall, overallCountMetrics, false)
	flushCounts(p, APP, getApp, appCountMetrics, false)
	local list = activeAddons
	for i = 1, #list do
		flushCounts(p, list[i], getAddOn, addOnCountMetrics, true)
	end
	p.secs = p.secs + (GetTime() - p.stretchAt)
	p.stretching = false
	wipe(p.baseActive)
end

local function makePeriod()
	return {
		total = {},
		acc = {},
		accActive = {},
		base = {},
		baseActive = {},
	}
end

local function resetPeriod(p, kind, name)
	p.kind = kind
	p.name = name
	p.success = nil
	p.date = date("%Y-%m-%d %H:%M")
	p.char = (UnitName("player") or "?") .. "-" .. (GetRealmName() or "?")
	p.secs = 0
	p.frames = 0
	p.stretching = false
	p.stretchAt = nil
	wipe(p.total)
	wipe(p.accActive)
	wipe(p.baseActive)
	if running then startStretch(p) end
	return p
end

local function addRecent(v, n, key, playTotal, bossTotal)
	if (not isSecret or not isSecret(v)) and type(v) == "number" then
		local add = v * n
		if playTotal then playTotal[key] = (playTotal[key] or 0) + add end
		if bossTotal then bossTotal[key] = (bossTotal[key] or 0) + add end
	end
end

-- Adds the last n frames' time to every recording in progress.
local function sample(n)
	frames = 0
	if n <= 0 then return end
	local play, boss = periods.play, periods.boss
	if not play and not boss then return end
	local playTotal = play and play.total
	local bossTotal = boss and boss.total

	if canOverall then addRecent(getOverall(recentMetric), n, ALL, playTotal, bossTotal) end
	if canApp then addRecent(getApp(recentMetric), n, APP, playTotal, bossTotal) end

	if canAddOn then
		local list = activeAddons
		local get = getAddOn
		local metric = recentMetric
		if bossTotal then
			for i = 1, #list do
				local name = list[i]
				local v = get(name, metric)
				if (not isSecret or not isSecret(v)) and type(v) == "number" then
					local add = v * n
					if playTotal then playTotal[name] = (playTotal[name] or 0) + add end
					bossTotal[name] = (bossTotal[name] or 0) + add
				end
			end
		elseif playTotal then
			for i = 1, #list do
				local name = list[i]
				local v = get(name, metric)
				if (not isSecret or not isSecret(v)) and type(v) == "number" then
					playTotal[name] = (playTotal[name] or 0) + v * n
				end
			end
		end
	end

	if play then play.frames = play.frames + n end
	if boss then boss.frames = boss.frames + n end
end

local ticker = CreateFrame("Frame")
ticker:Hide()
ticker:SetScript("OnUpdate", function()
	frames = frames + 1
	if frames >= RECENT_FRAMES then sample(frames) end
end)

local function resume()
	if running then return end
	running = true
	frames = 0
	if periods.play then startStretch(periods.play) end
	if periods.boss then startStretch(periods.boss) end
	ticker:Show()
end

local function pause()
	if not running then return end
	sample(frames)
	if periods.play then endStretch(periods.play) end
	if periods.boss then endStretch(periods.boss) end
	running = false
	ticker:Hide()
end

local function watch(name)
	if (isSecret and isSecret(name)) or type(name) ~= "string" or known[name] then return end
	known[name] = true
	allAddons[#allAddons + 1] = name
	if name:find("^Blizzard_") then
		isBlizz[name] = true
		blizzAddons[#blizzAddons + 1] = name
		if not watchBlizz then return end
	else
		userAddons[#userAddons + 1] = name
	end
	if periods.play and periods.play.stretching then initBase(periods.play, name, getAddOn, addOnCountMetrics, true) end
	if periods.boss and periods.boss.stretching then initBase(periods.boss, name, getAddOn, addOnCountMetrics, true) end
end

-- Syncs Blizzard module tracking with ns.opts.blizz so Blizzard_* addons are
-- skipped while hidden and tracked immediately if the user turns them on.
function Play.SyncBlizz()
	local want = ns.opts and ns.opts.blizz and true or false
	if want == watchBlizz then return end
	watchBlizz = want
	activeAddons = want and allAddons or userAddons
	if not (started and running) then return end
	local play, boss = periods.play, periods.boss
	local playActive = play and play.stretching
	local bossActive = boss and boss.stretching
	if not (playActive or bossActive) then return end
	local update = want and initBase or flushCounts
	for i = 1, #blizzAddons do
		local name = blizzAddons[i]
		if playActive then update(play, name, getAddOn, addOnCountMetrics, true) end
		if bossActive then update(boss, name, getAddOn, addOnCountMetrics, true) end
	end
end

local function avg(total, count, key)
	return count > 0 and round3((total[key] or 0) / count) or 0
end

-- What a recording shows: a saved one's shape, made from one in progress.
local function snapshot(p)
	local total, count = p.total, p.frames
	local rows = {}
	local rec = {
		kind = p.kind, name = p.name, date = p.date, char = p.char, success = p.success,
		secs = floor(p.secs + (p.stretching and GetTime() - p.stretchAt or 0)),
		frames = count, rows = rows,
		ms = avg(total, count, ALL),
		o = snapshotGlobalCounts(p, ALL, getOverall, overallCountMetrics),
		appMs = avg(total, count, APP),
		appO = snapshotGlobalCounts(p, APP, getApp, appCountMetrics),
	}
	local list = activeAddons
	for i = 1, #list do
		local name = list[i]
		rows[i] = {
			n = name,
			ms = avg(total, count, name),
			o = snapshotAddOnCounts(p, name),
			b = isBlizz[name],
		}
	end
	return rec
end

-- Adds rec to the front of the history, keeping the newest sessions and fights.
local function save(rec)
	local kept, count = { rec }, { [rec.kind] = 1 }
	for _, r in ipairs(ns.db.play) do
		count[r.kind] = (count[r.kind] or 0) + 1
		if count[r.kind] <= (r.kind == "boss" and MAX_FIGHTS or MAX_SESSIONS) then kept[#kept + 1] = r end
	end
	ns.db.play = kept
end

local function finish(kind)
	local p = periods[kind]
	if not p then return end
	if running then
		sample(frames)
		endStretch(p)
	end
	periods[kind] = nil
	if p.secs >= (kind == "boss" and MIN_FIGHT_SECS or MIN_SESSION_SECS) then
		save(snapshot(p))
	end
end

local events = CreateFrame("Frame")
events:SetScript("OnEvent", function(_, event, ...)
	if event == "ADDON_LOADED" then
		watch((...))
	elseif event == "LOADING_SCREEN_ENABLED" then
		loadingEvents = true
		pause()
	elseif event == "LOADING_SCREEN_DISABLED" then
		loadingEvents = true
		resume()
	elseif event == "ENCOUNTER_START" then
		local _, name = ...
		finish("boss")
		bossPeriod = bossPeriod or makePeriod()
		periods.boss = resetPeriod(bossPeriod, "boss",
			(not isSecret or not isSecret(name)) and type(name) == "string" and name or nil)
	elseif event == "ENCOUNTER_END" then
		local success = select(5, ...)
		if periods.boss and (not isSecret or not isSecret(success)) and type(success) == "number" then
			periods.boss.success = success == 1
		end
		finish("boss")
	elseif event == "PLAYER_LOGOUT" then
		finish("boss")
		finish("play")
	end
end)

-- Starts the play session's recording once the login's loading screen ends.
-- rows: the addons that loaded at login.
function Play.Start(rows)
	if started or Play.Problem() then return end
	started = true
	probeMetrics()
	watchBlizz = ns.opts and ns.opts.blizz and true or false
	activeAddons = watchBlizz and allAddons or userAddons
	watch(ADDON_NAME)
	for _, r in ipairs(rows) do watch(r.n) end
	if C_AddOns and C_AddOns.GetNumAddOns and C_AddOns.IsAddOnLoaded then
		for i = 1, C_AddOns.GetNumAddOns() do
			if C_AddOns.IsAddOnLoaded(i) then watch(C_AddOns.GetAddOnInfo(i)) end
		end
	end
	playPeriod = playPeriod or makePeriod()
	periods.play = resetPeriod(playPeriod, "play")
	for _, event in ipairs({ "ADDON_LOADED", "LOADING_SCREEN_ENABLED", "LOADING_SCREEN_DISABLED",
		"ENCOUNTER_START", "ENCOUNTER_END", "PLAYER_LOGOUT" }) do
		events:RegisterEvent(event)
	end
	C_Timer.After(LOADING_FALLBACK, function()
		if not loadingEvents then resume() end
	end)
end

-- The play session so far, then the saved recordings, newest first.
function Play.Recordings()
	local list = {}
	if periods.play then
		local live = snapshot(periods.play)
		live.live = true
		list[1] = live
	end
	for _, rec in ipairs(ns.db.play) do list[#list + 1] = rec end
	return list
end

function Play.IsLive()
	return periods.play ~= nil
end
