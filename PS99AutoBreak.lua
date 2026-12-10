--!nonstrict
-- PS99AutoBreak.lua  (Wrench, uwu)
-- Sources: UNSET values below = still missing from the user. ZoneRadius/timings = my assumptions, uncalibrated.

-- Loadstring re-run guard: stop the previous instance so connections don't stack.
local genv = (getgenv and getgenv()) or _G
if genv.__PS99AutoBreak and type(genv.__PS99AutoBreak.Stop) == "function" then
	pcall(genv.__PS99AutoBreak.Stop)
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local CONFIG = {
	-- Names from `workspace` down to the folder holding breakables. nil = unset (distinct from an empty table).
	-- [FROM USER LOG, build unknown] children of workspace.__THINGS.Coins are Folders with attributes Health, ID,
	-- Area, Name (e.g. "Dark Tech Crate"). That log showed Tech City / Dark Tech / Steampunk areas, so it may come from
	-- the main game and NOT from the PSX Classic world: UNVERIFIED for the event. Re-run discover() inside PSX Classic.
	BreakablesPath = { "__THINGS", "Coins" },

	-- [MISSING: from user] Names from `game` down to the break/damage remote.
	RemotePath = nil, -- e.g. { "ReplicatedStorage", "...", "..." }  <- fill from spy log
	RemoteKind = nil, -- "FireServer" or "InvokeServer", exactly as the spy log shows

	-- [MISSING: from user] Turns one breakable Instance into the exact argument list the remote expects.
	BuildArgs = nil, -- function(breakable: Instance): ...any

	-- [ASSUMPTION, uncalibrated] "Current zone" = within this many studs of your character.
	ZoneRadius = 150,
	-- [OPTIONAL] Only hit breakables whose Area attribute equals this (values seen in log: "Tech City", "Dark Tech", "Steampunk").
	-- nil = no area filter, radius only. Set it to the area you are standing in.
	AreaName = nil,
	TickInterval = 0.25, -- seconds between sweeps
	MaxPerTick = 20, -- hard bound per sweep
	PerTargetCooldown = 0.2, -- seconds before re-hitting the same breakable
	Hotkey = Enum.KeyCode.RightShift,

	-- Optional helpers (need executor support for hookmetamethod/getnamecallmethod)
	SpyOnStart = false, -- logs FireServer/InvokeServer calls so you can capture the break remote
}

---------------------------------------------------------------------------
-- Pure helpers (checkable without the game)
---------------------------------------------------------------------------

local function isFiniteVector(v)
	return v.X == v.X and v.Y == v.Y and v.Z == v.Z
		and math.abs(v.X) < 1e6 and math.abs(v.Y) < 1e6 and math.abs(v.Z) < 1e6
end

local function positionOf(inst)
	local target = inst
	if inst:IsA("Folder") then
		-- The breakables in the log are Folders; their contents were not shown, so use the first part found inside.
		target = inst:FindFirstChildWhichIsA("BasePart", true)
		if not target then return nil end
	end
	local pos
	if target:IsA("Model") then
		pos = target:GetPivot().Position
	elseif target:IsA("BasePart") then
		pos = target.Position
	else
		return nil
	end
	return isFiniteVector(pos) and pos or nil
end

-- Returns up to maxCount breakables within radius, nearest first.
local function selectInZone(candidates, origin, radius, maxCount, areaName)
	local picked = {}
	for _, inst in ipairs(candidates) do
		local pos = (areaName == nil or inst:GetAttribute("Area") == areaName) and positionOf(inst) or nil
		if pos then
			local dist = (pos - origin).Magnitude
			if dist <= radius then
				table.insert(picked, { inst = inst, dist = dist })
			end
		end
	end
	table.sort(picked, function(a, b) return a.dist < b.dist end)
	local result = {}
	for i = 1, math.min(#picked, maxCount) do
		result[i] = picked[i].inst
	end
	return result
end

local function resolvePath(root, path)
	local node = root
	for _, name in ipairs(path) do
		node = node and node:FindFirstChild(name)
		if not node then return nil end
	end
	return node
end

---------------------------------------------------------------------------
-- Discovery helpers (to fill the config)
---------------------------------------------------------------------------

-- Prints the busiest folders under workspace. The breakables folder is usually one of the largest.
local function discover()
	local rows = {}
	local function walk(node, path, depth)
		if depth > 3 then return end
		for _, child in ipairs(node:GetChildren()) do
			local count = #child:GetChildren()
			if count > 0 then
				table.insert(rows, { path = path .. "/" .. child.Name, count = count })
				walk(child, path .. "/" .. child.Name, depth + 1)
			end
		end
	end
	walk(workspace, "workspace", 1)
	table.sort(rows, function(a, b) return a.count > b.count end)
	for i = 1, math.min(#rows, 15) do
		print(("[discover] %5d children  %s"):format(rows[i].count, rows[i].path))
	end
end

local spyActive = false
local spyInstalled = false
local spyBaselineUntil = 0
local spySeen = {} -- remote full names that fired during the idle baseline (treated as background noise)
local spyPrinted = {} -- remote full name -> prints so far this run
local SPY_MAX_PRINTS = 5 -- per remote, per run

local function describe(v, depth)
	local t = typeof(v)
	if t == "Instance" then
		return "Instance:" .. v:GetFullName()
	elseif t == "table" then
		if depth >= 2 then return "table:{...}" end
		local parts, n = {}, 0
		for k, val in pairs(v) do
			n += 1
			if n > 6 then
				table.insert(parts, "...")
				break
			end
			table.insert(parts, describe(k, depth + 1) .. "=" .. describe(val, depth + 1))
		end
		return "table:{" .. table.concat(parts, ", ") .. "}"
	end
	return t .. ":" .. tostring(v)
end

-- True if a call argument points at something inside the breakables folder (the instance itself, or a child's name/ID).
local function mentionsBreakable(value, folder, depth)
	local t = typeof(value)
	if t == "Instance" then
		return value == folder or value:IsDescendantOf(folder)
	elseif t == "string" or t == "number" then
		return folder:FindFirstChild(tostring(value)) ~= nil
	elseif t == "table" and depth < 2 then
		for k, v in pairs(value) do
			if mentionsBreakable(k, folder, depth + 1) or mentionsBreakable(v, folder, depth + 1) then
				return true
			end
		end
	end
	return false
end

local function logCall(self, method, ...)
	local name = self:GetFullName()
	if os.clock() < spyBaselineUntil then
		spySeen[name] = true
		return
	end
	local args = table.pack(...)
	-- Show a call if its remote is new since the baseline, or if any argument points at a breakable.
	local relevant = not spySeen[name]
	if not relevant and CONFIG.BreakablesPath then
		local folder = resolvePath(workspace, CONFIG.BreakablesPath)
		if folder then
			for i = 1, args.n do
				if mentionsBreakable(args[i], folder, 0) then
					relevant = true
					break
				end
			end
		end
	end
	if not relevant then return end
	local count = (spyPrinted[name] or 0) + 1
	spyPrinted[name] = count
	if count > SPY_MAX_PRINTS then return end
	local parts = {}
	for i = 1, args.n do
		table.insert(parts, describe(args[i], 0))
	end
	print(("[spy] %s :%s(%s)"):format(name, method, table.concat(parts, ", ")))
end

local function stopSpy()
	spyActive = false
	print("[spy] silenced")
end

-- baselineSeconds: idle time to learn background remotes before logging (default 5). Do not break anything during it.
local function startSpy(baselineSeconds)
	if not (hookmetamethod and getnamecallmethod) then
		warn("[spy] executor has no hookmetamethod/getnamecallmethod, use a remote-spy tool instead")
		return
	end
	local window = baselineSeconds or 5
	spySeen = {}
	spyPrinted = {}
	spyBaselineUntil = os.clock() + window
	spyActive = true
	print(("[spy] learning background remotes for %d s, do NOT break anything yet"):format(window))
	task.delay(window, function()
		if spyActive then print("[spy] baseline done, break ONE breakable now") end
	end)
	if spyInstalled then return end
	spyInstalled = true -- hook stays installed for the session; stopping only silences logging
	local original
	original = hookmetamethod(game, "__namecall", function(self, ...)
		if spyActive and not (checkcaller and checkcaller()) then
			local method = getnamecallmethod()
			if (method == "FireServer" or method == "InvokeServer") and typeof(self) == "Instance" then
				pcall(logCall, self, method, ...) -- a logging error must never break the game's own call
			end
		end
		return original(self, ...)
	end)
end

---------------------------------------------------------------------------
-- Runtime
---------------------------------------------------------------------------

local function missingConfig()
	local missing = {}
	if CONFIG.BreakablesPath == nil then table.insert(missing, "BreakablesPath") end
	if CONFIG.RemotePath == nil then table.insert(missing, "RemotePath") end
	if CONFIG.RemoteKind ~= "FireServer" and CONFIG.RemoteKind ~= "InvokeServer" then
		table.insert(missing, "RemoteKind")
	end
	if CONFIG.BuildArgs == nil then table.insert(missing, "BuildArgs") end
	return missing
end

local connections = {}
local enabled = false
local accumulator = 0
local lastHit = setmetatable({}, { __mode = "k" })
local lastMissingWarn = -math.huge

local function sweep()
	local character = Players.LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not (humanoid and humanoid.Health > 0 and root and isFiniteVector(root.Position)) then return end

	local folder = resolvePath(workspace, CONFIG.BreakablesPath)
	local remote = resolvePath(game, CONFIG.RemotePath)
	if not (folder and remote) then
		-- Not found this frame: treated as failure, not zero. Warn at most every 10 s so it is visible but not spammy.
		local warnNow = os.clock()
		if warnNow - lastMissingWarn >= 10 then
			lastMissingWarn = warnNow
			warn("[AutoBreak] breakables folder or remote not found at the configured paths (are you inside the PSX Classic world?)")
		end
		return
	end

	local targets = selectInZone(folder:GetChildren(), root.Position, CONFIG.ZoneRadius, CONFIG.MaxPerTick, CONFIG.AreaName)
	local now = os.clock()
	for _, target in ipairs(targets) do
		if target.Parent and (not lastHit[target] or now - lastHit[target] >= CONFIG.PerTargetCooldown) then
			lastHit[target] = now
			local okArgs, args = pcall(function() return table.pack(CONFIG.BuildArgs(target)) end)
			if okArgs then
				local function send()
					if CONFIG.RemoteKind == "FireServer"
