-- flight_probe.lua : how Drone Siege drones are actually flown (keys, mouse, what the client sends), plus the source of the
-- flight scripts if the executor can decompile. The autopilot is rebuilt from this.
-- How to run it:
--   1. execute it in the lobby
--   2. launch a WASD quad (KVN / Kamik 10 / Combat FPV / VT-40), fly ~20 s: W, S, A, D, mouse left/right/up/down, Space/Shift
--      if they do anything, crash or detonate it
--   3. if you can, launch one more drone of another kind (Storm Shadow / Hornet) and fly it ~10 s
--   4. press Right Ctrl  -> clipboard + workspace/flight_report.txt, sources in workspace/ScrdsxSiege/src_dump/
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local CAS = game:GetService("ContextActionService")
local lp = Players.LocalPlayer
local env = (getgenv and getgenv()) or _G
if env.FlightProbe then pcall(env.FlightProbe.Stop) end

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
	if t == "CFrame" then
		local x, y, z = v:ToEulerAnglesYXZ()
		return ("CF%s look%s up%s ypr(%.1f,%.1f,%.1f)"):format(v3(v.Position), v3(v.LookVector), v3(v.UpVector), math.deg(y), math.deg(x), math.deg(z))
	end
	if t == "table" then
		if depth > 1 then return "{...}" end
		local p = {}
		for k, x in pairs(v) do p[#p + 1] = tostring(k) .. "=" .. fmt(x, depth + 1); if #p > 16 then p[#p + 1] = "..."; break end end
		return "{" .. table.concat(p, ", ") .. "}"
	end
	if t == "string" then return ("%q"):format(v:sub(1, 100)) end
	if t == "number" then return ("%.4g"):format(v) end
	return t .. ":" .. tostring(v)
end

-- 1. SOURCE (decompile) --------------------------------------------------------------------------------------------------------
local srcCount = 0
local function dumpSource(s)
	if not decompile then return end
	local ok, src = pcall(decompile, s)
	if not ok or type(src) ~= "string" or #src < 20 then log("decompile failed: " .. full(s)); return end
	local name = full(s):gsub("[^%w%._-]", "_")
	pcall(function()
		if makefolder then makefolder("ScrdsxSiege"); makefolder("ScrdsxSiege/src_dump") end
		writefile("ScrdsxSiege/src_dump/" .. name .. ".lua", src)
	end)
	srcCount = srcCount + 1
	log(("source saved: %s (%d chars)"):format(full(s), #src))
end
local WANT = { "fpv", "drone", "flight", "fly", "pilot", "input", "control", "camera", "hornet", "lancet", "shahed", "storm", "kvn" }
local function wanted(n)
	n = n:lower()
	for _, w in ipairs(WANT) do if n:find(w, 1, true) then return true end end
	return false
end
log("decompile available: " .. tostring(decompile ~= nil))
local fpv = RS:FindFirstChild("FPV")
if fpv then
	for _, d in ipairs(fpv:GetDescendants()) do if d:IsA("ModuleScript") then dumpSource(d) end end
end
for _, root in ipairs({ lp:FindFirstChild("PlayerScripts"), lp:FindFirstChild("PlayerGui"), lp.Character, RS }) do
	if root then
		for _, d in ipairs(root:GetDescendants()) do
			if (d:IsA("LocalScript") or (d:IsA("ModuleScript") and root ~= RS)) and wanted(d:GetFullName()) and not (fpv and d:IsDescendantOf(fpv)) then dumpSource(d) end
		end
	end
end
log(srcCount .. " sources saved")

-- 2. BOUND ACTIONS -------------------------------------------------------------------------------------------------------------
local function actions(why)
	local ok, all = pcall(function() return CAS:GetAllBoundActionInfo() end)
	if not ok then return end
	for name, info in pairs(all) do log(("   [%s] action %s : %s"):format(why, name, fmt(info))) end
end
actions("start")

-- 3. EVERYTHING THE CLIENT SENDS FOR THE DRONE (first 400 FPV calls, unmuted) ------------------------------------------------
local queue, n = {}, 0
pcall(function()
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		local m = getnamecallmethod()
		if active and (m == "FireServer" or m == "InvokeServer") and not checkcaller() then
			local p = self.Parent
			if p and p.Name == "FPV" or self.Name:find("Drone") or self.Name:find("Shahed") or self.Name:find("Hornet") then
				queue[#queue + 1] = { self, m, table.pack(...) }
			end
		end
		setnamecallmethod(m)
		return old(self, ...)
	end))
end)

-- 4. 8x A SECOND: keys held, mouse delta, InputRotation, drone instance + pose -------------------------------------------------
local KEYS = { "W", "A", "S", "D", "Q", "E", "Space", "LeftShift", "LeftControl", "R", "F" }
local mouseAcc = Vector2.zero
conns[#conns + 1] = UIS.InputChanged:Connect(function(i)
	if i.UserInputType == Enum.UserInputType.MouseMovement then mouseAcc = mouseAcc + Vector2.new(i.Delta.X, i.Delta.Y) end
end)
conns[#conns + 1] = UIS.InputBegan:Connect(function(i, gp)
	if active and i.UserInputType == Enum.UserInputType.Keyboard then log(("key down %s  gameProcessed=%s"):format(i.KeyCode.Name, tostring(gp))) end
end)
local session
pcall(function() session = require(fpv.DroneSession) end)
local lastDrone
local function getDrone()
	if session and session.GetDrone then
		local ok, r = pcall(session.GetDrone)
		if ok and r then return r, "GetDrone()" end
		ok, r = pcall(session.GetDrone, lp)
		if ok and r then return r, "GetDrone(lp)" end
	end
	return nil, "none"
end
local lastSample = 0
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	-- drain the send queue
	while #queue > 0 do
		local q = table.remove(queue, 1)
		n = n + 1
		if n <= 400 then
			local a = {}
			for i = 1, q[3].n do a[i] = fmt(q[3][i]) end
			log(("C>S %s %s (%s)"):format(q[2], full(q[1]), table.concat(a, " , ")))
		end
	end
	local now = os.clock()
	if now - lastSample < 0.125 then return end
	lastSample = now
	local id = lp:GetAttribute("ActiveDroneId")
	local d, how = getDrone()
	if not id and not d then mouseAcc = Vector2.zero; return end
	local held = {}
	for _, k in ipairs(KEYS) do if UIS:IsKeyDown(Enum.KeyCode[k]) then held[#held + 1] = k end end
	local line = ("fly id=%s  keys=[%s]  mouse=(%d,%d)  rot=%s"):format(tostring(id), table.concat(held, " "), mouseAcc.X, mouseAcc.Y, fmt(lp:GetAttribute("InputRotation")))
	mouseAcc = Vector2.zero
	if d ~= lastDrone then
		lastDrone = d
		log(("drone instance via %s: %s"):format(how, fmt(d)))
		if typeof(d) == "Instance" then
			local kids = {}
			for _, c in ipairs(d:GetDescendants()) do
				if not c:IsA("BasePart") or c == d or (d:IsA("Model") and c == d.PrimaryPart) then kids[#kids + 1] = c.ClassName .. " " .. c.Name end
				if #kids > 50 then break end
			end
			log("   drone parts / movers: " .. table.concat(kids, ", "))
			local pp = d:IsA("Model") and d.PrimaryPart or (d:IsA("BasePart") and d)
			if pp and isnetworkowner then log("   I own its physics: " .. tostring(select(2, pcall(isnetworkowner, pp)))) end
			if pp then log("   anchored=" .. tostring(pp.Anchored)) end
			actions("in drone")
		elseif type(d) == "table" then
			log("   drone is a table: " .. fmt(d))
		end
	end
	if typeof(d) == "Instance" then
		local ok, cf = pcall(function() return d:IsA("Model") and d:GetPivot() or d.CFrame end)
		local pp = d:IsA("Model") and d.PrimaryPart or (d:IsA("BasePart") and d)
		line = line .. ("  pose=%s  vel=%s"):format(ok and fmt(cf) or "?", pp and fmt(pp.AssemblyLinearVelocity) or "?")
	end
	local cam = workspace.CurrentCamera
	line = line .. ("  cam=%s %s"):format(cam.CameraType.Name, fmt(cam.CFrame))
	log(line)
end)
conns[#conns + 1] = lp.AttributeChanged:Connect(function(k)
	if active and k ~= "InputRotation" then log("~ player attr " .. k .. " = " .. fmt(lp:GetAttribute(k))) end
end)

-- 5. FINISH ------------------------------------------------------------------------------------------------------------------
local function stop()
	if not active then return end
	active = false
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	local txt = table.concat(out, "\n")
	pcall(function() writefile("flight_report.txt", txt) end)
	local ok = pcall(function() setclipboard(txt) end)
	print("[flight probe] done, " .. #out .. " lines" .. (ok and " (copied)" or "") .. " -> workspace/flight_report.txt, " .. srcCount .. " sources")
end
env.FlightProbe = { Stop = stop }
conns[#conns + 1] = UIS.InputBegan:Connect(function(i) if i.KeyCode == Enum.KeyCode.RightControl then stop() end end)
task.delay(300, stop)
print("[flight probe] running: launch a WASD quad, fly it ~20 s (W/S/A/D + mouse), then Right Ctrl")
