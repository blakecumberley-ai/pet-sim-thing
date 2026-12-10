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
	-- [FROM USER LOG, discover + [coin] lines, build unknown] children of workspace.__THINGS.Coins are Folders
	-- with attributes Health, ID, Area, Name (e.g. "Dark Tech Crate"). Picking this folder is my reading of that log.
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
local function startSpy()
	if not (hookmetamethod and getnamecallmethod) then
		warn("[spy] executor has no hookmetamethod/getnamecallmethod, use a remote-spy tool instead")
		return
	end
	spyActive = true
	if spyInstalled then return end
	spyInstalled = true -- hook stays installed for the session; stopping only silences logging
	local original
	original = hookmetamethod(game, "__namecall", function(self, ...)
		if spyActive and not (checkcaller and checkcaller()) then
			local method = getnamecallmethod()
			if (method == "FireServer" or method == "InvokeServer") and typeof(self) == "Instance" then
				local parts = {}
				for _, v in ipairs({ ... }) do
					table.insert(parts, typeof(v) .. ":" .. tostring(v))
				end
				print(("[spy] %s :%s(%s)"):format(self:GetFullName(), method, table.concat(parts, ", ")))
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

local function sweep()
	local character = Players.LocalPlayer.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not (humanoid and humanoid.Health > 0 and root and isFiniteVector(root.Position)) then return end

	local folder = resolvePath(workspace, CONFIG.BreakablesPath)
	local remote = resolvePath(game, CONFIG.RemotePath)
	if not (folder and remote) then return end -- not found this frame; treated as failure, not zero

	local targets = selectInZone(folder:GetChildren(), root.Position, CONFIG.ZoneRadius, CONFIG.MaxPerTick, CONFIG.AreaName)
	local now = os.clock()
	for _, target in ipairs(targets) do
		if target.Parent and (not lastHit[target] or now - lastHit[target] >= CONFIG.PerTargetCooldown) then
			lastHit[target] = now
			local okArgs, args = pcall(function() return table.pack(CONFIG.BuildArgs(target)) end)
			if okArgs then
				local function send()
					if CONFIG.RemoteKind == "FireServer" then
						remote:FireServer(table.unpack(args, 1, args.n))
					else
						remote:InvokeServer(table.unpack(args, 1, args.n))
					end
				end
				if CONFIG.RemoteKind == "InvokeServer" then
					task.spawn(function() pcall(send) end) -- InvokeServer yields
				else
					pcall(send)
				end
			end
		end
	end
end

local function stop()
	enabled = false
	spyActive = false
	for _, c in ipairs(connections) do c:Disconnect() end
	table.clear(connections)
	print("[AutoBreak] stopped")
end

local function start()
	local missing = missingConfig()
	if #missing > 0 then
		warn("[AutoBreak] gated, still unset: " .. table.concat(missing, ", ") .. " (run discover() / enable SpyOnStart)")
		return
	end
	enabled = true
	print("[AutoBreak] running")
end

table.insert(connections, RunService.Heartbeat:Connect(function(dt)
	if not enabled then return end
	accumulator += dt
	if accumulator < CONFIG.TickInterval then return end
	accumulator = 0
	local ok, err = pcall(sweep)
	if not ok then warn("[AutoBreak] sweep error: " .. tostring(err)) end
end))

table.insert(connections, UserInputService.InputBegan:Connect(function(input, processed)
	if processed or input.KeyCode ~= CONFIG.Hotkey then return end
	if enabled then enabled = false; print("[AutoBreak] paused") else start() end
end))

if CONFIG.SpyOnStart then startSpy() end

local api = { Config = CONFIG, Start = start, Stop = stop, Discover = discover, Spy = startSpy }
genv.__PS99AutoBreak = api
print("[AutoBreak] loaded, press RightShift to toggle")
return api
