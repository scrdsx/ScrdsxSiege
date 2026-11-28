-- Ka-52 aim: picks an enemy (players on foot, jets, helicopters, drones) and makes the Ka-52's weapons hit it.
-- Built from the decompiled PlayerScripts.Ka52Client + heli_probe (2026-11-28):
--   * your heli = workspace.Helicopters.<model> with attribute Pilot = your UserId (Ka52Client drives Root from its own sim)
--   * every 0.05 s the client sends Ka52System.Remote:FireServer("State", {cf=, vel=, ao=sightPos, ad=aimDir, ...});
--     ad = the camera look (gunner or third person). While "Gun" is true the server fires the 2A42 along ad
--     (client tracer: along ad when ad · nose >= 0.7, else straight along the nose; Speed 1960 st/s + heli velocity)
--   * Fire("ATGM", aimDir): the 9M127 Vikhr rides the beam ao + ad (guideATGM), so ad steers it for its whole flight
--   * Fire("IGLA", nil, targetModel): the client picks the target (bestTarget: hostile model, 40..5200 st, 18° cone,
--     1.4 s lock); "hostile" = OwnerUserId / Pilot player on the Defenders team
--   * Fire("ROCKET"): no aim sent, rockets leave along the nose
-- What this does (silent: your camera does not move):
--   * rewrites ad in State toward the target's intercept point, so the cannon and a flying Vikhr hit it
--   * rewrites the Vikhr launch direction the same way
--   * rewrites the Igla's target to ours when ours is an aircraft; "Igla now" key fires at it without the 1.4 s lock
-- UNVERIFIED: how strictly the server checks ad against the nose (we only aim inside the 0.7 cone the client uses) and
-- whether it re-checks the Igla cone/lock. Nothing here is tested in game yet.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local RS = game:GetService("ReplicatedStorage")
local lp = Players.LocalPlayer

local Heli = {
	Enabled = false, AutoAcquire = true, Targets = "Both", AimAt = "Torso", Lead = true,
	Fov = 45, Range = 5000, GunCone = 0.7, IglaOverride = true, Highlight = true,
	-- auto fire: cannon while the target is in the gun cone, in range and in sight; Igla at aircraft; Vikhr optional
	AutoGun = true, GunRange = 2500, AutoIgla = true, AutoAtgm = false,
	-- autopilot: hunts the nearest enemy anywhere, flies there by moving the mouse (the Ka-52 flies where the camera
	-- looks) and holds W/S for height; parks at Standoff and keeps the nose on the target
	Autopilot = false, Standoff = 700, CruiseAgl = 45, MaxKmh = 280,
	Target = nil, Info = "off",
}
local UIS = game:GetService("UserInputService")
local VIM = game:GetService("VirtualInputManager")
Heli.TargetModes = { "Both", "Players", "Aircraft" }
Heli.AimParts = { "Torso", "Head" }

local GUN_SPEED, ATGM_SPEED = 1960, 1200
local remote -- Ka52System.Remote, set by the hook
local conns = {}
local IGLA_RANGE = 5200

-- MY HELI -----------------------------------------------------------------------------------------------------------------------
local function myHeli()
	local f = workspace:FindFirstChild("Helicopters")
	if not f then return nil end
	for _, h in ipairs(f:GetChildren()) do
		if h:GetAttribute("Pilot") == lp.UserId then return h end
	end
	local ch = lp.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	local seat = hum and hum.SeatPart
	if seat then
		for _, h in ipairs(f:GetChildren()) do if seat:IsDescendantOf(h) then return h end end
	end
	return nil
end

-- TARGETS -----------------------------------------------------------------------------------------------------------------------
local function enemyPlayer(plr)
	return plr and plr ~= lp and (not lp.Team or plr.Team ~= lp.Team)
end

-- aircraft: same rule as the game's own hostile(), but "the other team" instead of a hard-coded Defenders
local function hostileCraft(m, heli)
	if m == heli or not m:IsA("Model") then return false end
	if m:GetAttribute("Detonated") or m:GetAttribute("Downed") or m:GetAttribute("Destroyed") then return false end
	if m:GetAttribute("Ka52Proxy") then return false end -- invisible stand-in the game keeps for each heli
	local owner = Players:GetPlayerByUserId(m:GetAttribute("OwnerUserId") or m:GetAttribute("Pilot") or 0)
	return enemyPlayer(owner)
end

local function craftPart(m)
	return m.PrimaryPart or m:FindFirstChild("Root") or m:FindFirstChildWhichIsA("BasePart")
end

-- every candidate as { key = instance used as the lock, pos, vel, air = bool, name }
local function candidates(heli)
	local list = {}
	if Heli.Targets ~= "Aircraft" then
		for _, plr in ipairs(Players:GetPlayers()) do
			if enemyPlayer(plr) and plr.Character then
				local ch = plr.Character
				local hum = ch:FindFirstChildOfClass("Humanoid")
				local hrp = ch:FindFirstChild("HumanoidRootPart")
				-- seated pilots fly their craft: those are aircraft targets, not foot targets
				if hum and hum.Health > 0 and hrp and not hum.SeatPart then
					local p = hrp.Position
					if Heli.AimAt == "Head" then local hd = ch:FindFirstChild("Head"); if hd then p = hd.Position end end
					list[#list + 1] = { key = ch, pos = p, vel = hrp.AssemblyLinearVelocity, air = false, name = plr.DisplayName }
				end
			end
		end
	end
	if Heli.Targets ~= "Players" then
		for _, fname in ipairs({ "Jets", "Helicopters", "Drones" }) do
			local f = workspace:FindFirstChild(fname)
			if f then
				for _, m in ipairs(f:GetChildren()) do
					if hostileCraft(m, heli) then
						local p = craftPart(m)
						if p then
							list[#list + 1] = { key = m, pos = p.Position, vel = p.AssemblyLinearVelocity, air = true,
								name = tostring(m:GetAttribute("DisplayName") or m:GetAttribute("ModelId") or m.Name) }
						end
					end
				end
			end
		end
	end
	return list
end

local function angleTo(look, dir) return math.deg(math.acos(math.clamp(look:Dot(dir.Unit), -1, 1))) end

local function pick(origin, look, list, ignoreFov)
	local best, bestScore
	for _, c in ipairs(list) do
		local d = c.pos - origin
		local dist = d.Magnitude
		if dist > 20 and dist <= Heli.Range then
			local ang = angleTo(look, d)
			if ignoreFov or ang <= Heli.Fov then
				local score = ang + dist * 0.002
				if not bestScore or score < bestScore then best, bestScore = c, score end
			end
		end
	end
	return best
end

-- where to point a shot leaving `origin` at `speed` (plus the heli's own velocity, like the game's tracers)
local function intercept(origin, myVel, c, speed)
	local rel = c.pos - origin
	if not Heli.Lead then return rel.Unit end
	local dv = c.vel - myVel
	local t = rel.Magnitude / speed
	for _ = 1, 3 do t = (rel + dv * t).Magnitude / speed end
	return (rel + dv * math.clamp(t, 0, 3)).Unit
end

-- STATE (updated every frame, read by the hook) -----------------------------------------------------------------------------------
local cur = { heli = nil, root = nil, target = nil } -- target = candidate table of the locked target this frame
local forcePick = false
function Heli.Relock() forcePick = true end
function Heli.Release() Heli.Target = nil end

local hl
local function showTarget(inst)
	if not Heli.Highlight then inst = nil end
	if not inst then if hl then hl.Adornee = nil end; return end
	if not hl then
		hl = Instance.new("Highlight")
		hl.FillColor = Color3.fromRGB(255, 70, 60); hl.OutlineColor = Color3.fromRGB(255, 230, 220)
		hl.FillTransparency = 0.55; hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
		local ok = pcall(function() hl.Parent = gethui and gethui() or game:GetService("CoreGui") end)
		if not ok then hl.Parent = workspace.CurrentCamera end
	end
	if hl.Adornee ~= inst then hl.Adornee = inst end
end

-- AUTOPILOT ---------------------------------------------------------------------------------------------------------------------
-- Ka52Client: flight heading = camera look (v_u_20) unless in gunner view; mouse delta turns it 0.0026 rad per pixel
-- (x+ = right, y+ = nose down); target pitch = asin(look.Y) * 0.85 (nose down = speed up). W / S move the collective, and
-- the client drops a key unless UserInputService:IsKeyDown is true, so the keys go through VirtualInputManager.
local MOUSE_RAD = 0.0026
local held = {}
local function hold(key, down)
	if (held[key] or false) == down then return end
	held[key] = down or nil
	pcall(function() VIM:SendKeyEvent(down, key, false, game) end)
end
local function releaseKeys()
	for k in pairs(held) do pcall(function() VIM:SendKeyEvent(false, k, false, game) end) end
	held = {}
end

local function debugField(name) -- from the game's own "Ka52Debug" player attribute (V km/h, agl m, mode)
	local s = lp:GetAttribute("Ka52Debug")
	return type(s) == "string" and s:match(name .. "=(%S+)") or nil
end

local focused = true
conns[#conns + 1] = UIS.WindowFocused:Connect(function() focused = true end)
conns[#conns + 1] = UIS.WindowFocusReleased:Connect(function() focused = false end)
local function canMouse()
	if not (focused and mousemoverel) then return false end
	if isrbxactive then local ok, a = pcall(isrbxactive); if ok and a == false then return false end end
	if UIS:GetFocusedTextBox() then return false end
	if Heli.MenuOpen and Heli.MenuOpen() then return false end
	return true
end

local function wrap(a) return (a + math.pi) % (2 * math.pi) - math.pi end
local function yawOf(v) return math.atan2(-v.X, -v.Z) end

local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude

local function fly(c)
	if debugField("mode") == "gunner" then Heli.APInfo = "gunner view: flight is frozen, switch back"; releaseKeys(); return end
	local root = cur.root
	local pos, vel = root.Position, root.AssemblyLinearVelocity
	local cam = workspace.CurrentCamera.CFrame.LookVector
	local flat = Vector3.new(c.pos.X - pos.X, 0, c.pos.Z - pos.Z)
	local dist = flat.Magnitude
	-- speed: close to Standoff and stop there; m/s like the game (0.28 m per stud)
	local maxMs = Heli.MaxKmh / 3.6
	local want = math.clamp((dist - Heli.Standoff) * 0.28 * 0.25, -12, maxMs)
	local fwd = Vector3.new(cam.X, 0, cam.Z)
	fwd = fwd.Magnitude > 0.01 and fwd.Unit or Vector3.zAxis
	local have = vel:Dot(fwd) * 0.28
	local pitch = math.clamp(-(want - have) * 0.025 - want * 0.004, -0.5, 0.3)
	local desYaw = dist > 1 and yawOf(flat) or yawOf(fwd)
	local dx = math.clamp(wrap(yawOf(cam) - desYaw) / MOUSE_RAD * 0.5, -150, 150)
	local dy = math.clamp((math.asin(math.clamp(cam.Y, -1, 1)) - pitch) / MOUSE_RAD * 0.5, -150, 150)
	if math.abs(dx) < 0.5 then dx = 0 end
	if math.abs(dy) < 0.5 then dy = 0 end
	if (dx ~= 0 or dy ~= 0) and canMouse() then pcall(mousemoverel, dx, dy) end
	-- height: hold CruiseAgl above the ground, climb over anything in the way ahead
	local agl = tonumber(debugField("agl")) or Heli.CruiseAgl
	rayParams.FilterDescendantsInstances = { cur.heli, c.key }
	local ahead = vel.Magnitude > 5 and workspace:Raycast(pos, vel.Unit * math.clamp(vel.Magnitude * 3, 150, 600), rayParams)
	local err = Heli.CruiseAgl - agl
	local up, down = err > 6 or ahead ~= nil, err < -6 and not ahead
	hold(Enum.KeyCode.W, up)
	hold(Enum.KeyCode.S, down)
	Heli.APInfo = ("AP: %d st to go, %d/%d km/h, agl %d m%s"):format(dist, have * 3.6, want * 3.6, agl, ahead and ", CLIMBING (obstacle)" or "")
end

-- AUTO FIRE ---------------------------------------------------------------------------------------------------------------------
local gunOn, lastIgla, lastAtgm = false, 0, 0
local function setGun(on)
	if gunOn == on or not remote then return end
	gunOn = on
	pcall(function() remote:FireServer("Gun", on) end)
end

local function inSight(from, c)
	rayParams.FilterDescendantsInstances = { cur.heli, c.key }
	return workspace:Raycast(from, c.pos - from, rayParams) == nil
end

local function autoFire(c)
	local root = cur.root
	local heli = cur.heli
	local dist = (c.pos - root.Position).Magnitude
	local dir = intercept(root.Position, root.AssemblyLinearVelocity, c, GUN_SPEED)
	local inCone = dir:Dot(root.CFrame.LookVector) >= Heli.GunCone
	local sight = inSight(root.Position, c)
	local reloading = (heli:GetAttribute("GunReloadUntil") or 0) > workspace:GetServerTimeNow()
	setGun(Heli.AutoGun and inCone and sight and dist <= Heli.GunRange and not reloading and (heli:GetAttribute("AmmoGUN") or 0) > 0)
	local now = os.clock()
	if Heli.AutoIgla and c.air and sight and dist <= IGLA_RANGE and dist > 60 and now - lastIgla > 2.5 and (heli:GetAttribute("AmmoIGLA") or 0) > 0 then
		lastIgla = now
		pcall(function() remote:FireServer("Fire", "IGLA", nil, c.key) end)
	end
	if Heli.AutoAtgm and not c.air and inCone and sight and dist <= 4000 and now - lastAtgm > 1.5 and (heli:GetAttribute("AmmoATGM") or 0) > 0 then
		lastAtgm = now
		pcall(function() remote:FireServer("Fire", "ATGM", (c.pos - root.Position).Unit) end)
	end
end

local function stopAll()
	setGun(false)
	releaseKeys()
end

local function step()
	cur.target = nil
	local heli = Heli.Enabled and myHeli()
	cur.heli = heli or nil
	cur.root = heli and (heli:FindFirstChild("Root") or heli.PrimaryPart) or nil
	if not (heli and cur.root) then
		Heli.Target = nil
		showTarget(nil)
		stopAll()
		Heli.Info = Heli.Enabled and "waiting for your Ka-52" or "off"
		return
	end
	local cam = workspace.CurrentCamera
	local origin, look = cam.CFrame.Position, cam.CFrame.LookVector
	local list = candidates(heli)
	local locked
	if Heli.Target then
		for _, c in ipairs(list) do if c.key == Heli.Target then locked = c; break end end
		if not locked then Heli.Target = nil end
	end
	if forcePick then
		forcePick = false
		local c = pick(origin, look, list, true)
		if c then locked = c; Heli.Target = c.key end
	elseif not locked and (Heli.AutoAcquire or Heli.Autopilot) then
		-- the autopilot hunts: anyone in range, not only inside the camera cone
		local c = pick(origin, look, list, Heli.Autopilot)
		if c then locked = c; Heli.Target = c.key end
	end
	showTarget(locked and locked.key)
	if not locked then
		stopAll()
		Heli.Info = ("in Ka-52, %d enemies in range, no target%s"):format(#list, Heli.Autopilot and " (AP holding)" or "")
		return
	end
	cur.target = locked
	if Heli.Autopilot then fly(locked) else releaseKeys() end
	autoFire(locked)
	local dist = (locked.pos - cur.root.Position).Magnitude
	local nose = cur.root.CFrame.LookVector
	local off = angleTo(nose, locked.pos - cur.root.Position)
	local inCone = nose:Dot((locked.pos - cur.root.Position).Unit) >= Heli.GunCone
	Heli.Info = ("-> %s%s  %d st  %.0f° off nose%s%s%s"):format(locked.name, locked.air and " (air)" or "", dist, off,
		inCone and "" or "  TURN TOWARD IT", gunOn and "  FIRING" or "",
		Heli.Autopilot and Heli.APInfo and ("\n" .. Heli.APInfo) or "")
end

-- THE HOOK ----------------------------------------------------------------------------------------------------------------------
local function aimFrom(origin, speed)
	local c = cur.target
	if not (c and cur.root and typeof(origin) == "Vector3") then return nil end
	local dir = intercept(origin, cur.root.AssemblyLinearVelocity, c, speed)
	if dir:Dot(cur.root.CFrame.LookVector) < Heli.GunCone then return nil end -- outside what the gun can do: leave it alone
	return dir
end

local hooked = false
local function hook()
	if hooked or not (hookmetamethod and getnamecallmethod and newcclosure and checkcaller) then return false end
	local ka = RS:FindFirstChild("Ka52System")
	remote = ka and ka:FindFirstChild("Remote")
	if not remote then return false end
	hooked = true
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		if self == remote and Heli.Enabled and not checkcaller() and getnamecallmethod() == "FireServer" then
			local a = table.pack(...)
			local what = a[1]
			if what == "State" and type(a[2]) == "table" then
				local dir = aimFrom(a[2].ao, GUN_SPEED)
				if dir then a[2].ad = dir end
			elseif what == "Fire" and a[2] == "ATGM" then
				local o = cur.root and cur.root.Position
				local dir = o and aimFrom(o, ATGM_SPEED)
				if dir then a[3] = dir end
			elseif what == "Fire" and a[2] == "IGLA" and Heli.IglaOverride then
				local c = cur.target
				if c and c.air and cur.root and (c.pos - cur.root.Position).Magnitude <= IGLA_RANGE then a[4] = c.key end
			end
			if setnamecallmethod then setnamecallmethod("FireServer") end
			return old(self, table.unpack(a, 1, a.n))
		end
		return old(self, ...)
	end))
	return true
end

-- fire an Igla at the current air target right now (no 1.4 s lock); ammo checked like the game does
function Heli.IglaNow()
	local c = cur.target
	if not (Heli.Enabled and c and c.air and cur.heli and remote) then return "no air target" end
	if (cur.heli:GetAttribute("AmmoIGLA") or 0) <= 0 then return "no Igla left" end
	if (c.pos - cur.root.Position).Magnitude > IGLA_RANGE then return "out of Igla range" end
	remote:FireServer("Fire", "IGLA", nil, c.key)
	return "Igla away at " .. c.name
end

local beat
function Heli.Start()
	if beat then return end
	local ok, hooked_ = pcall(hook)
	Heli.HookFailed = not (ok and hooked_)
	beat = RunService.Heartbeat:Connect(function()
		local ok, err = pcall(step)
		if not ok and Heli.Info ~= "error" then Heli.Info = "error"; warn("[ka52] " .. tostring(err)) end
	end)
end

function Heli.Destroy()
	Heli.Enabled = false
	pcall(stopAll)
	cur.target = nil
	if beat then beat:Disconnect(); beat = nil end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Heli
