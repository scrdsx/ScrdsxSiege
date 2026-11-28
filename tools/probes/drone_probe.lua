-- drone_probe.lua : first dump for a NEW game (a drone game). Game-agnostic: it finds out which game it is by itself.
-- How to run it:
--   1. execute it right after joining
--   2. play normally for a minute: spawn / deploy a drone, fly it, use every button it has (boost, shoot, drop, recall...),
--      buy / upgrade something once if the game has a shop, let the battery / fuel run down a bit if it has one
--   3. press Right Ctrl -> clipboard + workspace/drone_report.txt (stops by itself after 4 minutes)
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local MPS = game:GetService("MarketplaceService")
local Teams = game:GetService("Teams")
local lp = Players.LocalPlayer
local env = (getgenv and getgenv()) or _G
if env.DroneProbe then pcall(env.DroneProbe.Stop) end

local T0 = os.clock()
local out, active, conns = {}, true, {}
local function log(s) out[#out + 1] = ("[+%6.2f] %s"):format(os.clock() - T0, s) end
local function full(i) local ok, r = pcall(game.GetFullName, i); return ok and r or tostring(i) end
local function v3(v) return ("(%.1f,%.1f,%.1f)"):format(v.X, v.Y, v.Z) end
local function fmt(v, depth)
	depth = depth or 0
	local t = typeof(v)
	if t == "Instance" then return "<" .. v.ClassName .. " " .. full(v) .. ">" end
	if t == "Vector3" then return "V3" .. v3(v) end
	if t == "CFrame" then return "CF" .. v3(v.Position) .. " look" .. v3(v.LookVector) end
	if t == "table" then
		if depth > 1 then return "{...}" end
		local p = {}
		for k, x in pairs(v) do p[#p + 1] = tostring(k) .. "=" .. fmt(x, depth + 1); if #p > 14 then p[#p + 1] = "..."; break end end
		return "{" .. table.concat(p, ", ") .. "}"
	end
	if t == "string" then return ("%q"):format(v:sub(1, 80)) end
	return t == "number" and tostring(v) or (t .. ":" .. tostring(v))
end
local function attrs(i)
	local p = {}
	local ok, a = pcall(i.GetAttributes, i)
	if ok then for k, v in pairs(a) do p[#p + 1] = k .. "=" .. fmt(v) end end
	table.sort(p)
	return table.concat(p, "  ")
end
local DRONE_WORDS = { "drone", "uav", "quad", "rotor", "propel", "thrust", "battery", "fuel", "pilot", "fly", "flight", "hover", "altitude" }
local function droneName(s)
	s = s:lower()
	for _, w in ipairs(DRONE_WORDS) do if s:find(w, 1, true) then return true end end
	return false
end

-- 1. WHICH GAME ----------------------------------------------------------------------------------------------------------------
local info = {}
pcall(function() info = MPS:GetProductInfo(game.PlaceId) end)
log(("game: %q  place %d  universe %d  creator %s (%s)  created %s  updated %s"):format(tostring(info.Name), game.PlaceId, game.GameId,
	tostring(info.Creator and info.Creator.Name), tostring(info.Creator and info.Creator.CreatorType), tostring(info.Created), tostring(info.Updated)))
log("players " .. #Players:GetPlayers() .. "  server time " .. ("%.2f"):format(workspace:GetServerTimeNow()))
local tl = {}
for _, t in ipairs(Teams:GetTeams()) do tl[#tl + 1] = t.Name .. "(" .. #t:GetPlayers() .. ")" end
log("teams: " .. (#tl > 0 and table.concat(tl, ", ") or "none") .. "   my team: " .. tostring(lp.Team and lp.Team.Name))
log("player attributes: " .. attrs(lp))
local ls = lp:FindFirstChild("leaderstats")
if ls then local p = {}; for _, v in ipairs(ls:GetChildren()) do p[#p + 1] = v.Name .. "=" .. fmt(v:IsA("ValueBase") and v.Value or nil) end; log("leaderstats: " .. table.concat(p, "  ")) end
local function charInfo(why)
	local ch = lp.Character
	if not ch then log(why .. ": no character"); return end
	local p = {}
	for _, c in ipairs(ch:GetChildren()) do if not c:IsA("Accessory") then p[#p + 1] = c.Name .. ":" .. c.ClassName end end
	log(why .. " character attrs: " .. attrs(ch))
	log(why .. " character children: " .. table.concat(p, ", "))
end
charInfo("start")

-- 2. WORLD LAYOUT ------------------------------------------------------------------------------------------------------------
log("workspace top level:")
for _, c in ipairs(workspace:GetChildren()) do
	local n = 0; pcall(function() n = #c:GetDescendants() end)
	log(("   %s : %s  (%d desc)%s"):format(c.Name, c.ClassName, n, attrs(c) ~= "" and ("  attrs: " .. attrs(c)) or ""))
end

-- 3. REMOTES -----------------------------------------------------------------------------------------------------------------
local rem = {}
for _, root in ipairs({ RS, workspace }) do
	for _, d in ipairs(root:GetDescendants()) do
		if d:IsA("RemoteEvent") or d:IsA("RemoteFunction") or d:IsA("UnreliableRemoteEvent") or d:IsA("BindableEvent") and droneName(d.Name) then
			rem[#rem + 1] = d.ClassName .. " " .. full(d)
		end
	end
end
log(#rem .. " remotes:")
for i = 1, math.min(#rem, 250) do log("   " .. rem[i]) end

-- 4. DRONE OBJECTS -----------------------------------------------------------------------------------------------------------
local function describeModel(m, tag)
	local pp = m:IsA("Model") and m.PrimaryPart
	log(("== %s %s : %s  attrs: %s"):format(tag, full(m), m.ClassName, attrs(m)))
	if pp then log("     primary: " .. pp.Name .. " at " .. v3(pp.Position)) end
	local kinds = {}
	for _, d in ipairs(m:GetDescendants()) do
		local c = d.ClassName
		if d:IsA("Constraint") or d:IsA("BodyMover") or d:IsA("VehicleSeat") or d:IsA("Seat") or d:IsA("ValueBase") or d:IsA("LuaSourceContainer")
			or d:IsA("ProximityPrompt") or d:IsA("Attachment") and d.Name ~= "" and droneName(d.Name) then
			kinds[#kinds + 1] = c .. " " .. d:GetFullName():sub(#m:GetFullName() + 2) .. (d:IsA("ValueBase") and (" = " .. fmt(d.Value)) or "")
		end
	end
	for i = 1, math.min(#kinds, 40) do log("     " .. kinds[i]) end
	if pp and isnetworkowner then local ok, own = pcall(isnetworkowner, pp); log("     I own its physics: " .. tostring(ok and own)) end
end
local seenDrone = {}
local function findDrones(tag)
	local n = 0
	for _, root in ipairs({ workspace, RS, lp:FindFirstChild("Backpack") }) do
		if root then
			for _, d in ipairs(root:GetDescendants()) do
				if (d:IsA("Model") or d:IsA("Tool") or d:IsA("Folder")) and droneName(d.Name) and not seenDrone[d] then
					seenDrone[d] = true
					n = n + 1
					if n <= 25 then describeModel(d, tag) end
				end
			end
		end
	end
	log(("   [%s] %d drone-like objects"):format(tag, n))
end
findDrones("start")

-- 5. CLIENT CODE (names only) + config modules -------------------------------------------------------------------------------
local function listScripts(root, label)
	if not root then return end
	local p = {}
	for _, d in ipairs(root:GetDescendants()) do
		if d:IsA("LocalScript") or d:IsA("ModuleScript") then p[#p + 1] = d.ClassName:sub(1, 1) .. " " .. d:GetFullName():sub(#root:GetFullName() + 2) end
	end
	log(label .. " scripts (" .. #p .. "):")
	for i = 1, math.min(#p, 150) do log("   " .. p[i]) end
end
listScripts(lp:FindFirstChild("PlayerScripts"), "PlayerScripts")
listScripts(RS, "ReplicatedStorage")
for _, d in ipairs(RS:GetDescendants()) do
	if d:IsA("ModuleScript") and (droneName(d.Name) or d.Name:lower():find("config") or d.Name:lower():find("settings") or d.Name:lower():find("data")) then
		local ok, r = pcall(require, d)
		log("module " .. full(d) .. " -> " .. (ok and fmt(r) or ("require failed: " .. tostring(r))))
	end
end
local actors = 0
for _, d in ipairs(game:GetDescendants()) do if d:IsA("Actor") then actors = actors + 1; if actors <= 10 then log("Actor: " .. full(d)) end end end
log(actors .. " Actors")

-- 6. LIVE: camera subject, seat, new drones, C>S traffic --------------------------------------------------------------------
local cam = workspace.CurrentCamera
local function camLog() log(("camera: type=%s subject=%s"):format(tostring(cam.CameraType), cam.CameraSubject and full(cam.CameraSubject) or "nil")) end
camLog()
conns[#conns + 1] = cam:GetPropertyChangedSignal("CameraSubject"):Connect(function() if active then camLog(); task.delay(0.5, function() if active then findDrones("after camera change") end end) end end)
conns[#conns + 1] = cam:GetPropertyChangedSignal("CameraType"):Connect(function() if active then camLog() end end)
conns[#conns + 1] = workspace.DescendantAdded:Connect(function(d)
	if active and (d:IsA("Model") or d:IsA("Tool")) and droneName(d.Name) then task.delay(0.3, function() if active and d.Parent and not seenDrone[d] then seenDrone[d] = true; describeModel(d, "spawned") end end) end
end)
conns[#conns + 1] = lp.CharacterAdded:Connect(function() task.delay(1, function() charInfo("respawn") end) end)
conns[#conns + 1] = lp.AttributeChanged:Connect(function(k) if active then log("~ player attr " .. k .. " = " .. fmt(lp:GetAttribute(k))) end end)

local queue, count = {}, {}
pcall(function()
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		local m = getnamecallmethod()
		if active and (m == "FireServer" or m == "InvokeServer") and not checkcaller() then queue[#queue + 1] = { self, m, table.pack(...) } end
		setnamecallmethod(m)
		return old(self, ...)
	end))
end)
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	while #queue > 0 do
		local q = table.remove(queue, 1)
		local key = full(q[1])
		count[key] = (count[key] or 0) + 1
		if count[key] <= 12 then
			local a = {}
			for i = 1, q[3].n do a[i] = fmt(q[3][i]) end
			log(("C>S %s %s (%s)"):format(q[2], key, table.concat(a, " , ")))
		elseif count[key] == 13 then
			log("(" .. key .. " keeps firing, muted)")
		end
	end
end)
-- server -> client on every remote (first 6 each)
local sc = {}
for _, d in ipairs(RS:GetDescendants()) do
	if d:IsA("RemoteEvent") or d:IsA("UnreliableRemoteEvent") then
		conns[#conns + 1] = d.OnClientEvent:Connect(function(...)
			if not active then return end
			sc[d] = (sc[d] or 0) + 1
			if sc[d] > 6 then return end
			local a = table.pack(...)
			for i = 1, a.n do a[i] = fmt(a[i]) end
			log(("S>C %s (%s)"):format(full(d), table.concat(a, ", ", 1, a.n)))
		end)
	end
end

-- 7. HEAP: drone state tables (speed, battery, cooldowns...) --------------------------------------------------------------
local function heapScan(tag)
	if not getgc then log("no getgc"); return end
	local ok, gc = pcall(getgc, true)
	if not ok then return end
	local WORDS = { "drone", "battery", "fuel", "thrust", "altitude", "maxspeed", "speed", "boost", "cooldown", "range", "ammo", "health", "upgrade" }
	local seen, hits = {}, 0
	for _, t in ipairs(gc) do
		if type(t) == "table" then
			local keys, match, n = {}, 0, 0
			for k, v in next, t do
				n = n + 1
				if n > 50 then break end
				if type(k) == "string" then
					local lk = k:lower()
					for _, w in ipairs(WORDS) do if lk:find(w, 1, true) then match = match + 1; break end end
					keys[#keys + 1] = k .. "=" .. fmt(v, 2)
				end
			end
			if match >= 2 then -- two matching keys: real state tables, not every table with a "speed"
				table.sort(keys)
				local line = table.concat(keys, "  ")
				if not seen[line] then seen[line] = true; hits = hits + 1; if hits <= 60 then log(("   [heap %s] %s"):format(tag, line:sub(1, 450))) end end
			end
		end
	end
	log(("   [heap %s] %d tables"):format(tag, hits))
end
heapScan("start")
task.delay(60, function() if active then heapScan("60s"); findDrones("60s") end end)

-- 8. FINISH ------------------------------------------------------------------------------------------------------------------
local function stop()
	if not active then return end
	charInfo("end"); camLog(); heapScan("end")
	active = false
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	local txt = table.concat(out, "\n")
	pcall(function() writefile("drone_report.txt", txt) end)
	local ok = pcall(function() setclipboard(txt) end)
	print("[drone probe] done, " .. #out .. " lines" .. (ok and " (copied)" or "") .. " -> workspace/drone_report.txt")
end
env.DroneProbe = { Stop = stop }
conns[#conns + 1] = UIS.InputBegan:Connect(function(i) if i.KeyCode == Enum.KeyCode.RightControl then stop() end end)
task.delay(240, stop)
print("[drone probe] running: deploy and fly a drone, use its buttons, then press Right Ctrl")
