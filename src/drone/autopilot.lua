-- Drone autopilot (Operators): while you fly a drone it locks an enemy player and steers the drone into them.
-- What the drone dump (drone_report, 2026-11-28) established:
--   * flying = player attribute ActiveDroneId is set and the camera is Scriptable
--   * the game's steering state is the player attribute InputRotation (a CFrame at the origin whose LookVector is where the
--     drone is told to go), written every frame by the game, and sent to the server as
--     FPV.Input(session, counter, throttle, InputRotation) about 20 times a second
--   * the client reports its own impacts (FPV.ContactReport with the drone CFrame), so the drone is simulated on the client
--   * ReplicatedStorage.FPV.DroneSession has GetDrone() / GetSeat()
--   * enemies are the other Roblox Team (Operators vs Defenders)
-- Two ways to steer:
--   "Mouse"   (default) moves the mouse like you would: the game's own input code turns the drone, so its client sim, the
--             camera and what it sends the server all agree. Closed loop on the angle error, so the exact sensitivity does
--             not matter (Gain only sets how hard it pulls).
--   "Inject"  rewrites InputRotation every frame and the rotation in FPV.Input. Use it if Mouse does nothing (e.g. a drone
--             type that is not mouse-steered). UNVERIFIED which of the two the drone sim reads.
-- Throttle stays yours. Nothing here is tested in game yet.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local RS = game:GetService("ReplicatedStorage")
local lp = Players.LocalPlayer

local Pilot = {
	Enabled = false, AutoAcquire = true, Method = "Mouse", AimAt = "Torso", Lead = true,
	Cone = 70, Range = 2500, Gain = 5, MaxStep = 90, InvertPitch = false, TurnRate = 240, Highlight = true,
	Target = nil, Info = "off",
}
Pilot.Methods = { "Mouse", "Inject" }
Pilot.AimParts = { "Torso", "Feet", "Head" }

local focused = true
local conns = {}
conns[#conns + 1] = UIS.WindowFocused:Connect(function() focused = true end)
conns[#conns + 1] = UIS.WindowFocusReleased:Connect(function() focused = false end)

-- DRONE STATE ------------------------------------------------------------------------------------------------------------------
local DroneSession
local function session()
	if DroneSession == nil then
		DroneSession = false
		local f = RS:FindFirstChild("FPV")
		local m = f and f:FindFirstChild("DroneSession")
		if m and m:IsA("ModuleScript") then
			local ok, r = pcall(require, m)
			if ok and type(r) == "table" then DroneSession = r end
		end
	end
	return DroneSession or nil
end

local cachedId, cachedDrone
local function droneInstance()
	local s = session()
	if s and s.GetDrone then
		for _, arg in ipairs({ false, lp }) do
			local ok, r
			if arg then ok, r = pcall(s.GetDrone, arg) else ok, r = pcall(s.GetDrone) end
			if ok and typeof(r) == "Instance" and r.Parent then return r end
		end
	end
	local id = lp:GetAttribute("ActiveDroneId")
	if not id then return nil end
	if cachedId == id and cachedDrone and cachedDrone.Parent then return cachedDrone end
	cachedId, cachedDrone = id, nil
	for _, name in ipairs({ "Drones", "ReconDrones", "PlayerVehicles" }) do
		local f = workspace:FindFirstChild(name)
		local d = f and f:FindFirstChild(id, true)
		if d then cachedDrone = d; return d end
	end
	return nil
end

-- any of: an active drone id, a drone the game's session module hands back (quads may not switch the camera to Scriptable)
local function flying()
	if lp:GetAttribute("ActiveDroneId") ~= nil then return true end
	return droneInstance() ~= nil
end

local function dronePos()
	local d = droneInstance()
	if d then
		if d:IsA("BasePart") then return d.Position, "drone" end
		if d:IsA("Model") then
			local ok, cf = pcall(d.GetPivot, d)
			if ok then return cf.Position, "drone" end
		end
	end
	return workspace.CurrentCamera.CFrame.Position, "camera"
end

-- where the game is currently steering (InputRotation), else the camera
local function currentLook()
	local r = lp:GetAttribute("InputRotation")
	if typeof(r) == "CFrame" then return r.LookVector end
	return workspace.CurrentCamera.CFrame.LookVector
end

-- smoothed drone velocity from its position (works whoever owns the physics)
local lastPos, vel = nil, Vector3.zero
local function trackVelocity(pos, dt)
	if lastPos and dt > 0 then
		local v = (pos - lastPos) / dt
		if v.Magnitude < 2000 then vel = vel:Lerp(v, math.clamp(dt * 8, 0, 1)) end
	end
	lastPos = pos
end

-- TARGETS ----------------------------------------------------------------------------------------------------------------------
local function aimPoint(ch)
	local hrp = ch:FindFirstChild("HumanoidRootPart")
	if not hrp then return nil end
	if Pilot.AimAt == "Head" then local h = ch:FindFirstChild("Head"); return h and h.Position or hrp.Position end
	if Pilot.AimAt == "Feet" then return hrp.Position - Vector3.new(0, 2.6, 0) end
	return hrp.Position
end

local function validEnemy(plr)
	if plr == lp or not plr.Parent then return nil end
	if lp.Team and plr.Team == lp.Team then return nil end
	local ch = plr.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not (hum and hum.Health > 0) or ch:FindFirstChildOfClass("ForceField") then return nil end
	return ch
end

local function angleTo(look, dir)
	return math.deg(math.acos(math.clamp(look:Dot(dir.Unit), -1, 1)))
end

-- best target: smallest angle off where the drone is heading, inside the cone and range (ignoreCone: anyone in range)
local function pick(pos, look, ignoreCone)
	local best, bestScore
	for _, plr in ipairs(Players:GetPlayers()) do
		local ch = validEnemy(plr)
		local p = ch and aimPoint(ch)
		if p then
			local d = p - pos
			local dist = d.Magnitude
			if dist > 1 and dist <= Pilot.Range then
				local ang = angleTo(look, d)
				if ignoreCone or ang <= Pilot.Cone then
					local score = ang + dist * 0.004
					if not bestScore or score < bestScore then best, bestScore = plr, score end
				end
			end
		end
	end
	return best
end

-- intercept point: where the target will be when the drone gets there
local function intercept(pos, ch)
	local p = aimPoint(ch)
	if not p then return nil end
	local dist = (p - pos).Magnitude
	if not Pilot.Lead or dist < 25 then return p end
	local hrp = ch:FindFirstChild("HumanoidRootPart")
	local tv = hrp and hrp.AssemblyLinearVelocity or Vector3.zero
	local t = math.clamp(dist / math.max(vel.Magnitude, 25), 0, 3)
	return p + tv * t
end

-- STEERING ---------------------------------------------------------------------------------------------------------------------
local function wrap(a) return (a + math.pi) % (2 * math.pi) - math.pi end
local function yawOf(v) return math.atan2(-v.X, -v.Z) end
local function pitchOf(v) return math.asin(math.clamp(v.Unit.Y, -1, 1)) end

local function canMoveMouse()
	if not (focused and mousemoverel) then return false end
	if isrbxactive then local ok, a = pcall(isrbxactive); if ok and a == false then return false end end
	if UIS:GetFocusedTextBox() then return false end
	if Pilot.MenuOpen and Pilot.MenuOpen() then return false end
	return true
end

local function steerMouse(look, dir)
	local yawErr = math.deg(wrap(yawOf(look) - yawOf(dir)))       -- + = target is to the right
	local pitchErr = math.deg(pitchOf(dir) - pitchOf(look))       -- + = target is above
	local dx = math.clamp(yawErr * Pilot.Gain, -Pilot.MaxStep, Pilot.MaxStep)
	local dy = math.clamp(-pitchErr * Pilot.Gain, -Pilot.MaxStep, Pilot.MaxStep)
	if Pilot.InvertPitch then dy = -dy end
	if math.abs(dx) < 0.5 then dx = 0 end
	if math.abs(dy) < 0.5 then dy = 0 end
	if (dx ~= 0 or dy ~= 0) and canMoveMouse() then pcall(mousemoverel, dx, dy) end
end

-- Inject: the rotation we want this frame, turned toward the target at TurnRate
local injectCF -- read by the FPV.Input hook
local function steerInject(look, dir, dt)
	local ang = angleTo(look, dir)
	local maxStep = Pilot.TurnRate * dt
	local newLook = dir.Unit
	if ang > maxStep and ang > 0.01 then
		local axis = look:Cross(dir)
		if axis.Magnitude > 1e-4 then newLook = CFrame.fromAxisAngle(axis.Unit, math.rad(maxStep)) * look end
	end
	injectCF = CFrame.lookAt(Vector3.zero, newLook)
	pcall(function() lp:SetAttribute("InputRotation", injectCF) end)
end

local hooked = false
local function hookInput()
	if hooked or not (hookmetamethod and getnamecallmethod and newcclosure) then return end
	local fpv = RS:FindFirstChild("FPV")
	local remote = fpv and fpv:FindFirstChild("Input")
	if not remote then return end
	hooked = true
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		if injectCF and self == remote and getnamecallmethod() == "FireServer" and not checkcaller() then
			local a = table.pack(...)
			for i = 1, a.n do if typeof(a[i]) == "CFrame" then a[i] = injectCF; break end end
			return old(self, table.unpack(a, 1, a.n))
		end
		return old(self, ...)
	end))
end

-- HIGHLIGHT ----------------------------------------------------------------------------------------------------------------------
local hl
local function showTarget(ch)
	if not Pilot.Highlight then ch = nil end
	if not ch then if hl then hl.Adornee = nil end; return end
	if not hl then
		hl = Instance.new("Highlight")
		hl.FillColor = Color3.fromRGB(255, 70, 60); hl.OutlineColor = Color3.fromRGB(255, 230, 220)
		hl.FillTransparency = 0.55; hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
		local ok = pcall(function() hl.Parent = gethui and gethui() or game:GetService("CoreGui") end)
		if not ok then hl.Parent = workspace.CurrentCamera end
	end
	if hl.Adornee ~= ch then hl.Adornee = ch end
end

-- PER FRAME --------------------------------------------------------------------------------------------------------------------
local forcePick = false
function Pilot.Relock() forcePick = true end
function Pilot.Release() Pilot.Target = nil end

local function step(dt)
	injectCF = nil
	if not (Pilot.Enabled and flying()) then
		Pilot.Target, lastPos, vel = nil, nil, Vector3.zero
		showTarget(nil)
		Pilot.Info = Pilot.Enabled and "waiting for a drone" or "off"
		return
	end
	local pos, src = dronePos()
	trackVelocity(pos, dt)
	local look = currentLook()

	if Pilot.Target and not validEnemy(Pilot.Target) then Pilot.Target = nil end
	if forcePick then forcePick = false; Pilot.Target = pick(pos, look, true) or Pilot.Target
	elseif not Pilot.Target and Pilot.AutoAcquire then Pilot.Target = pick(pos, look, false) end

	local ch = Pilot.Target and validEnemy(Pilot.Target)
	showTarget(ch)
	if not ch then Pilot.Info = ("flying (%s pos), no target"):format(src); return end
	local aim = intercept(pos, ch)
	if not aim then return end
	local dir = aim - pos
	if dir.Magnitude < 0.5 then return end
	if Pilot.Method == "Inject" then steerInject(look, dir, dt) else steerMouse(look, dir) end
	Pilot.Info = ("-> %s  %d st  %.0f°  %d st/s  (%s pos, %s)"):format(Pilot.Target.DisplayName, dir.Magnitude, angleTo(look, dir), vel.Magnitude, src, Pilot.Method)
end

local beat
function Pilot.Start()
	if beat then return end
	pcall(hookInput)
	beat = RunService.Heartbeat:Connect(function(dt)
		local ok, err = pcall(step, dt)
		if not ok and Pilot.Info ~= "error" then Pilot.Info = "error"; warn("[autopilot] " .. tostring(err)) end
	end)
end

function Pilot.Destroy()
	Pilot.Enabled = false
	injectCF = nil
	if beat then beat:Disconnect(); beat = nil end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Pilot
