-- missile_probe.lua : how Drone Siege missiles (above all the Su-27's R-27ER / R-73) reach the client, plus their source.
-- How to run it:
--   1. execute it anywhere (lobby is fine): it decompiles Su27System / MissileVisuals / radar-warning scripts right away
--   2. fly a drone where a Su-27 or SAM will shoot at you; get shot at (or shot down) a couple of times
--   3. press Right Ctrl  -> clipboard + workspace/missile_report.txt, sources in workspace/ScrdsxSiege/src_dump/
local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local lp = Players.LocalPlayer
local env = (getgenv and getgenv()) or _G
if env.MissileProbe then pcall(env.MissileProbe.Stop) end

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
		if depth > 2 then return "{...}" end
		local p = {}
		for k, x in pairs(v) do p[#p + 1] = tostring(k) .. "=" .. fmt(x, depth + 1); if #p > 24 then p[#p + 1] = "..."; break end end
		return "{" .. table.concat(p, ", ") .. "}"
	end
	if t == "string" then return ("%q"):format(v:sub(1, 120)) end
	if t == "number" then return ("%.6g"):format(v) end
	return t .. ":" .. tostring(v)
end
local function args(...)
	local a, n = {}, select("#", ...)
	for i = 1, n do a[i] = fmt((select(i, ...))) end
	return table.concat(a, " , ")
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
local WANT = { "su27", "missile", "radar", "airdefense", "warning", "r60", "r73", "r27", "ordnance", "sam", "locker", "flare", "chaff", "ecm", "jam" }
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

-- module tables worth having as data (configs)
for _, d in ipairs(RS:GetDescendants()) do
	if d:IsA("ModuleScript") and wanted(d:GetFullName()) and d.Name:lower():find("config") then
		local ok, r = pcall(require, d)
		if ok then log("config " .. full(d) .. " -> " .. fmt(r)) end
	end
end

-- 2. EVERY REMOTE THE SERVER FIRES THAT LOOKS MISSILE-RELATED (StreamFast sampled: 1 in 10) -----------------------------------
local fastN = 0
for _, d in ipairs(RS:GetDescendants()) do
	if (d:IsA("RemoteEvent") or d:IsA("UnreliableRemoteEvent")) and wanted(d:GetFullName()) then
		conns[#conns + 1] = d.OnClientEvent:Connect(function(...)
			if not active then return end
			if d.Name == "StreamFast" then fastN = fastN + 1; if fastN % 10 ~= 1 then return end end
			log(("S>C %s (%s)"):format(full(d), args(...)))
		end)
	end
end

-- 3. WORLD: missile instances appearing, my drone, player attributes about locks / warnings ----------------------------------
for _, name in ipairs({ "Su27Missiles", "Su27Ordnance", "LocalMissileVisuals", "ClientBlastFX" }) do
	local f = workspace:FindFirstChild(name)
	if f then
		conns[#conns + 1] = f.ChildAdded:Connect(function(c)
			task.defer(function()
				local p = c:IsA("BasePart") and c or c:FindFirstChildWhichIsA("BasePart", true)
				log(("+ %s.%s (%s) attrs=%s pos=%s vel=%s"):format(name, c.Name, c.ClassName, fmt(c:GetAttributes()),
					p and v3(p.Position) or "?", p and v3(p.AssemblyLinearVelocity) or "?"))
			end)
		end)
	end
end
conns[#conns + 1] = lp.AttributeChanged:Connect(function(k)
	if active and k ~= "InputRotation" and k ~= "LocalThrottlePercent" and k ~= "EffectiveThrottlePercent" and k ~= "EffectiveAngularResponse" then
		log("~ player attr " .. k .. " = " .. fmt(lp:GetAttribute(k)))
	end
end)
local session
pcall(function() session = require(RS.FPV.DroneSession) end)
local last = 0
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	local now = os.clock()
	if now - last < 0.5 then return end
	last = now
	local d = session and session.GetDrone and select(2, pcall(session.GetDrone, lp))
	local pp = typeof(d) == "Instance" and (d:IsA("Model") and d.PrimaryPart or d)
	if pp and pp:IsA("BasePart") then log(("drone %s pos=%s vel=%s"):format(tostring(d:GetAttribute("ModelId")), v3(pp.Position), v3(pp.AssemblyLinearVelocity))) end
end)

-- 4. FINISH --------------------------------------------------------------------------------------------------------------------
local function stop()
	if not active then return end
	active = false
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	local txt = table.concat(out, "\n")
	pcall(function() writefile("missile_report.txt", txt) end)
	local ok = pcall(function() setclipboard(txt) end)
	print("[missile probe] done, " .. #out .. " lines" .. (ok and " (copied)" or "") .. " -> workspace/missile_report.txt, " .. srcCount .. " sources")
end
env.MissileProbe = { Stop = stop }
conns[#conns + 1] = UIS.InputBegan:Connect(function(i) if i.KeyCode == Enum.KeyCode.RightControl then stop() end end)
task.delay(600, stop)
print("[missile probe] running: fly where a Su-27 / SAM shoots at you, get shot at a couple of times, then Right Ctrl")
