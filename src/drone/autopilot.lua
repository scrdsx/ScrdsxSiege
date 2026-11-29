-- Drone autopilot (Operators): while you fly a drone it locks an enemy player and flies the drone into them.
-- Built from the decompiled client flight script (PlayerScripts.DroneInput, flight_probe 2026-11-28):
--   * your drone = FPV.DroneSession.GetDrone(LocalPlayer) (player.ActiveDrone in workspace.Drones, OwnerUserId = you);
--     its body is drone.PrimaryPart, and the CLIENT simulates it: DroneInput applies forces every PreSimulation, aligns it
--     with the "FlightOrientation" AlignOrientation and even writes AssemblyLinearVelocity itself (FlightEnvelope.CapSpeed)
--   * steering state is a local upvalue; the InputRotation attribute is only a copy (writing it does nothing)
--   * speed limit = FlightEnvelope.LimitKmh(cf, body) / FlightEnvelope.STUDS_TO_KMH  (km/h -> studs/s)
--   * mouse movement goes through UserInputService.InputChanged -> applyLookDelta; W/S (or Z/X on some drones) is throttle
-- Steering methods:
--   "Direct" (default) every PreSimulation, points the drone body's velocity and nose at the intercept point, turning at
--            most Turn rate, at the game's own speed limit for that drone (times Speed %). Written to the body itself
--            (velocity, CFrame rotation, FlightOrientation target), so it does not matter whether our PreSimulation handler
--            runs before or after the game's. Works for every drone type: it does not depend on how a type reads input.
--   "Mouse"  moves the mouse like a player would (closed loop on the angle to the target). Only the mouse-aimed drones.
-- Nothing here is tested in game yet.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local RS = game:GetService("ReplicatedStorage")
local lp = Players.LocalPlayer

local Pilot = {
	Enabled = false, AutoAcquire = true, Method = "Direct", AimAt = "Torso", Lead = true,
	Cone = 70, Range = 2500, Gain = 5, MaxStep = 90, InvertPitch = false, TurnRate = 360, SpeedPct = 100, Highlight = true,
	-- missile dodge: runs with the autopilot (DodgeAlways: also while you fly by hand); takes the drone for the dodge only
	-- Beam (fly across the missile's path) from DodgeHorizon out, then reverse hard at BreakTime: a homing missile that has
	-- been leading us one way cannot turn back fast enough. Breaking early (the old way) just let it re-aim.
	Dodge = true, DodgeAlways = false, DodgeHorizon = 3, BreakTime = 0.6, DodgeDive = true,
	Target = nil, Info = "off", Dodging = false,
	-- Forced: a player picked in the menu list. The autopilot goes only for them, at any range and outside the cone;
	-- while they are dead / on your team / gone it waits instead of switching to someone else.
	Forced = nil,
}
local Missiles = __import("drone/missiles")
Pilot.Methods = { "Direct", "Mouse" }
Pilot.AimParts = { "Torso", "Feet", "Head" }

local focused = true
local conns = {}
conns[#conns + 1] = UIS.WindowFocused:Connect(function() focused = true end)
conns[#conns + 1] = UIS.WindowFocusReleased:Connect(function() focused = false end)

-- DRONE STATE ------------------------------------------------------------------------------------------------------------------
local function fpvModule(name)
	local f = RS:FindFirstChild("FPV")
	local m = f and f:FindFirstChild(name)
	if m and m:IsA("ModuleScript") then
		local ok, r = pcall(require, m)
		if ok and type(r) == "table" then return r end
	end
	return false
end

local DroneSession
local function session()
	if DroneSession == nil then DroneSession = fpvModule("DroneSession") end
	return DroneSession or nil
end

local function droneInstance()
	local s = session()
	if s and s.GetDrone then
		local ok, r = pcall(s.GetDrone, lp)
		if ok and typeof(r) == "Instance" and r.Parent then return r end
	end
	local av = lp:FindFirstChild("ActiveDrone")
	local d = av and av:IsA("ObjectValue") and av.Value
	if d and d.Parent then return d end
	return nil
end

local function droneBody()
	local d = droneInstance()
	if not d then return nil end
	if d:IsA("Model") then return d.PrimaryPart or d:FindFirstChildWhichIsA("BasePart") end
	return d:IsA("BasePart") and d or nil
end

local Envelope
local function speedLimit(body)
	if Envelope == nil then Envelope = fpvModule("FlightEnvelope") end
	if Envelope and Envelope.LimitKmh and Envelope.STUDS_TO_KMH then
		local ok, kmh = pcall(Envelope.LimitKmh, body.CFrame, body)
		if ok and type(kmh) == "number" and kmh > 0 then return kmh / Envelope.STUDS_TO_KMH end
	end
	return 120 -- studs/s fallback when FlightEnvelope cannot be required
end

local function flying()
	if lp:GetAttribute("ActiveDroneId") ~= nil then return true end
	return droneInstance() ~= nil
end

local function dronePos()
	local body = droneBody()
	if body then return body.Position, "drone", body end
	return workspace.CurrentCamera.CFrame.Position, "camera", nil
end

-- where the drone is going: its velocity when moving, else its nose; without a body, the game's steering copy / camera
local function currentLook(body)
	if body then
		local v = body.AssemblyLinearVelocity
		if v.Magnitude > 15 then return v.Unit end
		return body.CFrame.LookVector
	end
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

-- intercept point: where the target will be when the drone gets there (closing speed at least 25 st/s)
local function intercept(pos, ch, speed)
	local p = aimPoint(ch)
	if not p then return nil end
	local dist = (p - pos).Magnitude
	if not Pilot.Lead or dist < 25 then return p end
	local hrp = ch:FindFirstChild("HumanoidRootPart")
	local tv = hrp and hrp.AssemblyLinearVelocity or Vector3.zero
	local t = math.clamp(dist / math.max(speed, 25), 0, 3)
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

-- Direct: turn the current heading toward dir by at most TurnRate * dt
local function turnToward(look, dir, dt)
	local ang = angleTo(look, dir)
	local maxStep = Pilot.TurnRate * dt
	if ang <= maxStep or ang < 0.01 then return dir.Unit end
	local axis = look:Cross(dir)
	if axis.Magnitude < 1e-4 then -- target straight behind: pick any perpendicular axis
		axis = look:Cross(Vector3.yAxis)
		if axis.Magnitude < 1e-4 then axis = Vector3.xAxis end
	end
	return (CFrame.fromAxisAngle(axis.Unit, math.rad(maxStep)) * look).Unit
end

-- writes heading into the body: AlignOrientation target, CFrame rotation, zero spin, velocity at the drone's speed limit
local function steerDirect(body, look, dir, dt, turnMul, minPct)
	local heading = turnToward(look, dir, dt * (turnMul or 1))
	local speed = speedLimit(body) * math.clamp(math.max(Pilot.SpeedPct, minPct or 0), 10, 150) / 100
	local up = math.abs(heading.Y) > 0.98 and body.CFrame.LookVector or Vector3.yAxis -- avoid a degenerate up vector
	local rot = CFrame.lookAt(Vector3.zero, heading, up)
	local fo = body:FindFirstChild("FlightOrientation")
	if fo and fo:IsA("AlignOrientation") then fo.CFrame = rot end
	body.CFrame = CFrame.new(body.Position) * rot
	body.AssemblyAngularVelocity = Vector3.zero
	body.AssemblyLinearVelocity = heading * speed
	return speed
end

-- Dodge: break perpendicular to the missile's line of sight, on the side we are already sliding toward (keeps our speed
-- across its path, which is what makes a homing missile overshoot), diving if there is room under us
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
local function perpTo(v, los)
	local s = v - los * v:Dot(los)
	if s.Magnitude < 1e-3 then
		s = los:Cross(Vector3.yAxis)
		if s.Magnitude < 1e-3 then s = Vector3.xAxis end
	end
	return s.Unit
end

-- returns heading, phase. The side is chosen once per missile (the way we already slide) and flipped once at BreakTime.
local function dodgeHeading(body, m, t)
	local pos = body.Position
	local los = (pos - m.pos).Unit
	if not m.side then
		local v = body.AssemblyLinearVelocity
		m.side = perpTo(v.Magnitude > 5 and v or los:Cross(Vector3.yAxis), los)
	end
	local phase = "beam"
	-- known turn rate (Su-27 missiles): reversing makes its lead point jump by ~2 * our cross speed / its speed (radians);
	-- break when it can no longer turn that far in the time left, with a margin. Unknown missiles use the slider.
	local breakAt = Pilot.BreakTime
	if m.turn and m.turn > 0 then
		local cross = math.max(body.AssemblyLinearVelocity.Magnitude, speedLimit(body))
		local need = 2 * cross / math.max(m.vel.Magnitude, m.maxSpeed or 1500, 1)
		breakAt = math.clamp(0.8 * need / m.turn, 0.12, Pilot.BreakTime)
	end
	if t <= breakAt then
		if not m.broke then m.broke = true; m.side = -m.side end
		phase = "BREAK"
	end
	local side = perpTo(m.side, los)
	m.side = side
	if Pilot.DodgeDive and phase == "beam" then
		rayParams.FilterDescendantsInstances = { body.Parent or body }
		if not workspace:Raycast(pos, Vector3.new(0, -60, 0), rayParams) then side = (side - Vector3.yAxis * 0.35).Unit end
	end
	return side, phase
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

-- for the player list: what a player is to us right now (label, colour)
function Pilot.TagFor(plr)
	if lp.Team and plr.Team == lp.Team then return "TEAM", Color3.fromRGB(120, 170, 255) end
	local ch = plr.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not (hum and hum.Health > 0) then return "DEAD", Color3.fromRGB(130, 120, 110) end
	return "ENEMY", Color3.fromRGB(255, 110, 95)
end

-- shared target logic; returns body, look, dir, src (dir nil when there is nothing to steer at)
local function resolve(dt)
	if not (Pilot.Enabled and flying()) then
		Pilot.Target, lastPos, vel = nil, nil, Vector3.zero
		showTarget(nil)
		Pilot.Info = Pilot.Enabled and "waiting for a drone" or "off"
		return nil
	end
	local pos, src, body = dronePos()
	trackVelocity(pos, dt)
	local look = currentLook(body)

	local forced = Pilot.Forced
	if forced and not forced.Parent then forced = nil; Pilot.Forced = nil end
	if forced then
		forcePick = false
		Pilot.Target = validEnemy(forced) and forced or nil
	else
		if Pilot.Target and not validEnemy(Pilot.Target) then Pilot.Target = nil end
		if forcePick then forcePick = false; Pilot.Target = pick(pos, look, true) or Pilot.Target
		elseif not Pilot.Target and Pilot.AutoAcquire then Pilot.Target = pick(pos, look, false) end
	end

	local ch = Pilot.Target and validEnemy(Pilot.Target)
	showTarget(ch)
	if not ch then
		if forced then
			local why = (lp.Team and forced.Team == lp.Team) and "is on your team" or "is dead / respawning"
			Pilot.Info = ("waiting: %s %s"):format(forced.DisplayName, why)
		else
			Pilot.Info = ("flying (%s pos), no target"):format(src)
		end
		return nil
	end
	local closing = vel.Magnitude
	if body and Pilot.Method == "Direct" then closing = math.max(closing, speedLimit(body) * Pilot.SpeedPct / 100) end
	local aim = intercept(pos, ch, closing)
	if not aim then return nil end
	local dir = aim - pos
	if dir.Magnitude < 0.5 then return nil end
	return body, look, dir, src
end

local function report(look, dir, src, speed)
	Pilot.Info = ("-> %s%s  %d st  %.0f°  %d st/s  (%s pos, %s)"):format(
		Pilot.Target.DisplayName, Pilot.Forced and " [picked]" or "", dir.Magnitude, angleTo(look, dir), speed or vel.Magnitude, src, Pilot.Method)
end

-- Mouse runs on Heartbeat (input feeds the next frame), Direct on PreSimulation (right before the physics step)
local function stepMouse(dt)
	if Pilot.Method ~= "Mouse" or Pilot.Dodging then return end
	local _, look, dir, src = resolve(dt)
	if not dir then return end
	steerMouse(look, dir)
	report(look, dir, src)
end

local function stepDirect(dt)
	if Pilot.Method ~= "Direct" then return end
	local body, look, dir, src = resolve(dt)
	if not dir then return end
	if not body then Pilot.Info = "Direct: no drone body found (try Mouse)"; return end
	local speed = steerDirect(body, look, dir, dt)
	report(look, dir, src, speed)
end

-- PreSimulation: a missile threat wins over everything, else normal Direct steering
local function stepPre(dt)
	if Pilot.Dodge and (Pilot.Enabled or Pilot.DodgeAlways) and flying() then
		local body = droneBody()
		if body then
			local m, t, miss = Missiles.Threat(body.Position, body.AssemblyLinearVelocity, Pilot.DodgeHorizon, droneInstance())
			if m then
				Pilot.Dodging = true
				local heading, phase = dodgeHeading(body, m, t)
				-- the break is a snap (velocity is ours to write), the beam a fast turn; both at least the drone's full speed
				if phase == "BREAK" then steerDirect(body, currentLook(body), heading, dt, 8, 130)
				else steerDirect(body, currentLook(body), heading, dt, 2, 100) end
				Pilot.Info = ("DODGING %s (%s)  %.1f s out  miss %d st"):format(m.kind, phase, t, miss)
				return
			end
		end
	end
	Pilot.Dodging = false
	stepDirect(dt)
end

local function guarded(fn)
	return function(dt)
		local ok, err = pcall(fn, dt)
		if not ok and Pilot.Info ~= "error" then Pilot.Info = "error"; warn("[autopilot] " .. tostring(err)) end
	end
end

local beat, presim
function Pilot.Start()
	if beat then return end
	Missiles.Start()
	beat = RunService.Heartbeat:Connect(guarded(stepMouse))
	presim = RunService.PreSimulation:Connect(guarded(stepPre))
end

-- one line for the menu: missiles in the air + any Su-27 event names we have not mapped yet
function Pilot.MissileInfo()
	local u = {}
	for k, n in pairs(Missiles.Unknown) do u[#u + 1] = k .. "x" .. n end
	return ("%d in the air%s"):format(Missiles.Count(), #u > 0 and ("  | Su27: " .. table.concat(u, " ")) or "")
end

function Pilot.Destroy()
	Pilot.Enabled = false
	Pilot.Dodging = false
	Missiles.Destroy()
	if beat then beat:Disconnect(); beat = nil end
	if presim then presim:Disconnect(); presim = nil end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Pilot
