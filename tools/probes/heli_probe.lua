-- heli_probe.lua : how the Ka-52 is flown and how it fires (what the client sends for each weapon), plus the source of the
-- Ka-52 scripts. The helicopter autopilot / aim is built from this.
-- How to run it:
--   1. execute it (lobby or at the helipad): it decompiles the Ka-52 scripts right away
--   2. spawn the Ka-52, take off, fly ~20 s: every movement key you use + mouse in all directions
--   3. fire EVERY weapon at least twice: cannon, Vikhr ATGM (with lock if it has one), rockets, Igla (lock a jet/drone if you
--      can), flares; switch weapons the way you normally do
--   4. press Right Ctrl  -> clipboard + workspace/heli_report.txt, sources in workspace/ScrdsxSiege/src_dump/
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local CAS = game:GetService("ContextActionService")
local lp = Players.LocalPlayer
local env = (getgenv and getgenv()) or _G
if env.HeliProbe then pcall(env.HeliProbe.Stop) end

local T0 = os.clock()
local out, active, conns = {}, true, {}
local function log(s) out[#out + 1] = ("[+%6.2f] %s"):format(os.clock() - T0, s) end
local function full(i) local ok, r = pcall(game.GetFullName, i); return ok and r or tostring(i) end
local function v3(v) return ("(%.2f,%.2f,%.2f)"):format(v.X, v.Y, v.Z) end
local function fmt(v, depth)
	depth = depth or 0
	local t = typeof(v)
	if t == "Instance" then return "<" .. v.ClassName .. " " .. full(v) .. ">" end
	if t == "Vector3" then return "V3" .. v3(v) end
	if t == "Vector2" then return ("V2(%.2f,%.2f)"):format(v.X, v.Y) end
	if t == "CFrame" then return "CF" .. v3(v.Position) .. " look" .. v3(v.LookVector) end
	if t == "table" then
		if depth > 2 then return "{...}" end
		local p = {}
		for k, x in pairs(v) do p[#p + 1] = tostring(k) .. "=" .. fmt(x, depth + 1); if #p > 24 then p[#p + 1] = "..."; break end end
		return "{" .. table.concat(p, ", ") .. "}"
	end
	if t == "string" then return ("%q"):format(v:sub(1, 120)) end
	if t == "number" then return ("%.5g"):format(v) end
	return t .. ":" .. tostring(v)
end
local function packed(a)
	local r = {}
	for i = 1, a.n do r[i] = fmt(a[i]) end
	return table.concat(r, " , ")
end

-- 1. SOURCE ----------------------------------------------------------------------------------------------------------------------
local srcCount = 0
local function dumpSource(s)
	if not decompile then return end
	local ok, src = pcall(decompile, s)
	if not ok or type(src) ~= "string" or #src < 20 then log("decompile failed: " .. full(s)); return end
	pcall(function()
		if makefolder then makefolder("ScrdsxSiege"); makefolder("ScrdsxSiege/src_dump") end
		writefile("ScrdsxSiege/src_dump/" .. full(s):gsub("[^%w%._-]", "_") .. ".lua", src)
	end)
	srcCount = srcCount + 1
	log(("source saved: %s (%d chars)"):format(full(s), #src))
end
local WANT = { "ka52", "heli", "vikhr", "atgm", "rocket", "igla", "flare", "gunner", "airterminal", "helipad", "aircraft" }
local function wanted(n)
	n = n:lower()
	for _, w in ipairs(WANT) do if n:find(w, 1, true) then return true end end
	return false
end
log("decompile available: " .. tostring(decompile ~= nil))
for _, root in ipairs({ RS, lp:FindFirstChild("PlayerScripts"), lp:FindFirstChild("PlayerGui") }) do
	if root then
		for _, d in ipairs(root:GetDescendants()) do
			if (d:IsA("LocalScript") or d:IsA("ModuleScript")) and wanted(d:GetFullName()) then dumpSource(d) end
		end
	end
end
log(srcCount .. " sources saved")
local ka = RS:FindFirstChild("Ka52System")
if ka then
	for _, d in ipairs(ka:GetChildren()) do log("Ka52System child: " .. d.ClassName .. " " .. d.Name) end
	local ok, cfg = pcall(require, ka:FindFirstChild("Config"))
	if ok then log("Ka52System.Config -> " .. fmt(cfg)) end
end

-- 2. WHAT THE CLIENT SENDS (all remotes while in the heli, first 600) + what the Ka-52 remote sends back ------------------------
local queue, n = {}, 0
pcall(function()
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		local m = getnamecallmethod()
		if active and (m == "FireServer" or m == "InvokeServer") and not checkcaller() then
			queue[#queue + 1] = { self, m, table.pack(...) }
		end
		setnamecallmethod(m)
		return old(self, ...)
	end))
end)
if ka then
	for _, d in ipairs(ka:GetDescendants()) do
		if d:IsA("RemoteEvent") or d:IsA("UnreliableRemoteEvent") then
			local k = 0
			conns[#conns + 1] = d.OnClientEvent:Connect(function(...)
				k = k + 1
				if active and (k <= 300 or k % 20 == 0) then log(("S>C %s (%s)"):format(full(d), packed(table.pack(...)))) end
			end)
		end
	end
end

-- 3. 8x A SECOND: keys, mouse, heli instance + pose + attributes; changes of attributes on the heli and the player -----------
local KEYS = { "W", "A", "S", "D", "Q", "E", "Space", "LeftShift", "LeftControl", "R", "F", "G", "X", "C", "V", "One", "Two", "Three", "Four", "Five" }
local mouseAcc = Vector2.zero
conns[#conns + 1] = UIS.InputChanged:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseMovement then mouseAcc = mouseAcc + Vector2.new(i.Delta.X, i.Delta.Y) end
end)
conns[#conns + 1] = UIS.InputBegan:Connect(function(i, gp)
	if active and (i.UserInputType == Enum.UserInputType.Keyboard or i.UserInputType.Name:find("MouseButton")) then
		log(("input down %s %s  gameProcessed=%s"):format(i.UserInputType.Name, i.KeyCode.Name, tostring(gp)))
	end
end)
local function myHeli()
	local f = workspace:FindFirstChild("Helicopters")
	if not f then return nil end
	local ch = lp.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	local seat = hum and hum.SeatPart
	if seat then
		for _, h in ipairs(f:GetChildren()) do if seat:IsDescendantOf(h) then return h, "seat" end end
	end
	for _, h in ipairs(f:GetChildren()) do
		for _, k in ipairs({ "Pilot", "PilotUserId", "OwnerUserId", "Owner", "Gunner" }) do
			local v = h:GetAttribute(k)
			if v == lp.UserId or v == lp.Name then return h, "attr " .. k end
		end
	end
	return nil
end
local lastHeli, heliConn, lastSample = nil, nil, 0
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	while #queue > 0 do
		local q = table.remove(queue, 1)
		n = n + 1
		local name = q[1].Name
		-- skip the drone input spam; keep everything else
		if n <= 600 and not (q[1].Parent and q[1].Parent.Name == "FPV" and name == "Input") then
			log(("C>S %s %s (%s)"):format(q[2], full(q[1]), packed(q[3])))
		end
	end
	local now = os.clock()
	if now - lastSample < 0.125 then return end
	lastSample = now
	local h, how = myHeli()
	if h ~= lastHeli then
		lastHeli = h
		if heliConn then heliConn:Disconnect(); heliConn = nil end
		log(("heli: %s via %s  attrs=%s"):format(fmt(h), tostring(how), h and fmt(h:GetAttributes()) or "-"))
		if h then
			local kids = {}
			for _, c in ipairs(h:GetDescendants()) do
				if not c:IsA("BasePart") or c == h.PrimaryPart or c.Name:find("Root") or c.Name:find("Seat") or c.Name:find("Gun") then
					kids[#kids + 1] = c.ClassName .. " " .. c:GetFullName():sub(#h:GetFullName() + 2)
				end
				if #kids > 120 then break end
			end
			log("   heli parts / movers: " .. table.concat(kids, ", "))
			local pp = h.PrimaryPart
			if pp and isnetworkowner then log("   I own its physics: " .. tostring(select(2, pcall(isnetworkowner, pp)))) end
			heliConn = h.AttributeChanged:Connect(function(k) log("~ heli attr " .. k .. " = " .. fmt(h:GetAttribute(k))) end)
			local ok, all = pcall(function() return CAS:GetAllBoundActionInfo() end)
			if ok then for a, info in pairs(all) do log("   action " .. a .. " : " .. fmt(info)) end end
		end
	end
	if not h then mouseAcc = Vector2.zero; return end
	local held = {}
	for _, k in ipairs(KEYS) do if UIS:IsKeyDown(Enum.KeyCode[k]) then held[#held + 1] = k end end
	local pp = h.PrimaryPart
	local cam = workspace.CurrentCamera
	log(("fly keys=[%s] mouse=(%d,%d) pose=%s vel=%s cam=%s %s"):format(table.concat(held, " "), mouseAcc.X, mouseAcc.Y,
		fmt(h:GetPivot()), pp and fmt(pp.AssemblyLinearVelocity) or "?", cam.CameraType.Name, fmt(cam.CFrame)))
	mouseAcc = Vector2.zero
end)
conns[#conns + 1] = lp.AttributeChanged:Connect(function(k)
	if active and k ~= "InputRotation" then log("~ player attr " .. k .. " = " .. fmt(lp:GetAttribute(k))) end
end)

-- what can be targeted: jets / helis / drones folders at start
for _, name in ipairs({ "Jets", "Helicopters", "Drones" }) do
	local f = workspace:FindFirstChild(name)
	if f then
		for _, c in ipairs(f:GetChildren()) do log(("world %s.%s (%s) attrs=%s"):format(name, c.Name, c.ClassName, fmt(c:GetAttributes()))) end
	end
end

-- 4. FINISH --------------------------------------------------------------------------------------------------------------------
local function stop()
	if not active then return end
	active = false
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if heliConn then heliConn:Disconnect() end
	local txt = table.concat(out, "\n")
	pcall(function() writefile("heli_report.txt", txt) end)
	local ok = pcall(function() setclipboard(txt) end)
	print("[heli probe] done, " .. #out .. " lines" .. (ok and " (copied)" or "") .. " -> workspace/heli_report.txt, " .. srcCount .. " sources")
end
env.HeliProbe = { Stop = stop }
conns[#conns + 1] = UIS.InputBegan:Connect(function(i) if i.KeyCode == Enum.KeyCode.RightControl then stop() end end)
task.delay(600, stop)
print("[heli probe] running: spawn the Ka-52, fly, fire every weapon twice, then Right Ctrl")
