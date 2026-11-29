-- Ka-52: target pick (auto or a player picked in the menu), silent aim, auto fire and an autopilot that flies the heli itself.
-- Built from the decompiled PlayerScripts.Ka52Client + Ka52System.Config (2026-11-28/29):
--   * your heli = workspace.Helicopters.<model> with attribute Pilot = your UserId; Ka52Client simulates it locally in a
--     RenderStep bound as "Ka52Flight" at Camera-1 (simulate(state, dt) in 120 Hz substeps, then writes Root CFrame/velocity)
--   * simulate reads its controls from upvalues: the flight aim CFrame (yaw = heading to turn to, asin(look.Y) * 0.85 = nose
--     pitch, clamped -MaxPitch..0.349 rad; nose down = forward speed), the held-key table + a "keep" table (a key stays held
--     while keep[key] is set, so no real key press is needed), and in gunner view state.flightAim instead of the aim CFrame
--   * W raises the collective 0.45/s, S lowers it 1.1/s; 0.35 s after the last W/S, AltHold trims the collective so vertical
--     speed goes to 0. AGL = Root.Y - GearHeight (9.556) - ground below. MaxSpeed 83.3 m/s, 0.28 m per stud
--   * every 0.05 s the client sends Remote:FireServer("State", {ao = sight pos, ad = aim dir, ...}); while "Gun" is true the
--     server fires the 2A42 along ad (client tracer: from Root.Gun along ad when ad · nose >= 0.7, 1960 st/s + heli velocity,
--     straight line, no drop). Fire("ATGM", dir) beam-rides ao + ad; Fire("IGLA", nil, model) client-picked target
-- Autopilot "Direct": finds simulate with getgc and writes those upvalues before Ka52Flight runs each frame (exact, no mouse).
-- Fallback "Mouse" (no getgc / debug.setupvalue): moves the mouse 0.0026 rad per px and presses W/S with VirtualInputManager.
-- UNVERIFIED: the server's check of ad against the nose, the Igla re-check, and all of this in a live server.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local RS = game:GetService("ReplicatedStorage")
local UIS = game:GetService("UserInputService")
local VIM = game:GetService("VirtualInputManager")
local lp = Players.LocalPlayer

local Heli = {
	Enabled = false, AutoAcquire = true, Targets = "Both", AimAt = "Torso", Lead = true,
	Fov = 45, Range = 5000, GunCone = 0.7, IglaOverride = true, Highlight = true,
	-- auto fire: cannon while the target is in the gun cone, in range and in sight; Igla at aircraft; Vikhr optional
	AutoGun = true, GunRange = 2500, AutoIgla = true, AutoAtgm = false,
	-- autopilot: flies to Standoff from the target with the nose on it, CruiseAgl over the highest ground ahead
	Autopilot = false, Standoff = 700, CruiseAgl = 45, MaxKmh = 280, Climb = 12, Sink = 7,
	-- Forced: a player picked in the menu list; locked whatever the range / cone, on foot or in any aircraft they own
	Forced = nil,
	Target = nil, Info = "off", APInfo = nil,
}
Heli.TargetModes = { "Both", "Players", "Aircraft" }
Heli.AimParts = { "Torso", "Head" }

local SM = 0.28                -- metres per stud (Config.StudMeters)
local GEAR = 9.556             -- Config.GearHeight: Root sits this far above the ground when parked
local MAX_PITCH, MAX_UP = 0.4886921905584123, 0.3490658503988659
local GUN_SPEED, ATGM_SPEED = 1960, 1200
local IGLA_RANGE = 5200
local remote -- Ka52System.Remote, set by the hook
local conns = {}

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

local function craftOwner(m)
	return Players:GetPlayerByUserId(m:GetAttribute("OwnerUserId") or m:GetAttribute("Pilot") or 0)
end

-- aircraft: same rule as the game's own hostile(), but "the other team" instead of a hard-coded Defenders
local function liveCraft(m, heli)
	if m == heli or not m:IsA("Model") then return false end
	if m:GetAttribute("Detonated") or m:GetAttribute("Downed") or m:GetAttribute("Destroyed") then return false end
	if m:GetAttribute("Ka52Proxy") then return false end -- invisible stand-in the game keeps for each heli
	return true
end

local function craftPart(m)
	return m.PrimaryPart or m:FindFirstChild("Root") or m:FindFirstChildWhichIsA("BasePart")
end

local function footEntry(plr, seatedToo)
	local ch = plr.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
	-- seated pilots fly their craft: those are aircraft targets, not foot targets (unless nothing else is left of them)
	if not (hum and hum.Health > 0 and hrp) or (hum.SeatPart and not seatedToo) then return nil end
	local p = hrp.Position
	if Heli.AimAt == "Head" then local hd = ch:FindFirstChild("Head"); if hd then p = hd.Position end end
	return { key = ch, pos = p, vel = hrp.AssemblyLinearVelocity, air = false, name = plr.DisplayName, plr = plr }
end

local CRAFT_FOLDERS = { "Jets", "Helicopters", "Drones" }

-- every candidate as { key = instance used as the lock, pos, vel, air, name, plr = owner }
local function candidates(heli)
	local list = {}
	if Heli.Targets ~= "Aircraft" then
		for _, plr in ipairs(Players:GetPlayers()) do
			if enemyPlayer(plr) then
				local e = footEntry(plr, false)
				if e then list[#list + 1] = e end
			end
		end
	end
	if Heli.Targets ~= "Players" then
		for _, fname in ipairs(CRAFT_FOLDERS) do
			local f = workspace:FindFirstChild(fname)
			if f then
				for _, m in ipairs(f:GetChildren()) do
					local owner = liveCraft(m, heli) and craftOwner(m)
					local p = owner and enemyPlayer(owner) and craftPart(m)
					if p then
						list[#list + 1] = { key = m, pos = p.Position, vel = p.AssemblyLinearVelocity, air = true, plr = owner,
							name = tostring(m:GetAttribute("DisplayName") or m:GetAttribute("ModelId") or m.Name) .. " (" .. owner.DisplayName .. ")" }
					end
				end
			end
		end
	end
	return list
end

-- the picked player: their aircraft if they fly one (any folder, whatever the Targets filter), else them on foot / seated
local function forcedEntry(plr, heli)
	if not enemyPlayer(plr) then return nil end
	for _, fname in ipairs(CRAFT_FOLDERS) do
		local f = workspace:FindFirstChild(fname)
		if f then
			for _, m in ipairs(f:GetChildren()) do
				if liveCraft(m, heli) and craftOwner(m) == plr then
					local p = craftPart(m)
					if p then
						return { key = m, pos = p.Position, vel = p.AssemblyLinearVelocity, air = true, plr = plr,
							name = tostring(m:GetAttribute("DisplayName") or m.Name) .. " (" .. plr.DisplayName .. ")" }
					end
				end
			end
		end
	end
	return footEntry(plr, true)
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

-- where to point a shot leaving `origin` at `speed` plus the heli's own velocity (how the game launches its rounds):
-- solve |rel + dv t| = speed t exactly (dv = target vel - my vel), so a crossing target is led right at any range
local function intercept(origin, myVel, c, speed)
	local rel = c.pos - origin
	if not Heli.Lead then return rel.Unit end
	local dv = c.vel - myVel
	local a = dv:Dot(dv) - speed * speed
	local b = 2 * rel:Dot(dv)
	local cc = rel:Dot(rel)
	local t
	if math.abs(a) < 1e-6 then
		t = b ~= 0 and -cc / b or 0
	else
		local disc = b * b - 4 * a * cc
		if disc >= 0 then
			local s = math.sqrt(disc)
			local t1, t2 = (-b - s) / (2 * a), (-b + s) / (2 * a)
			t = math.min(t1, t2) > 0 and math.min(t1, t2) or math.max(t1, t2)
		end
	end
	if not t or t <= 0 then t = rel.Magnitude / speed end
	return (rel + dv * math.clamp(t, 0, 4)).Unit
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

-- for the player list: what a player is to the heli right now
function Heli.TagFor(plr)
	if lp.Team and plr.Team == lp.Team then return "TEAM", Color3.fromRGB(120, 170, 255) end
	for _, fname in ipairs(CRAFT_FOLDERS) do
		local f = workspace:FindFirstChild(fname)
		if f then
			for _, m in ipairs(f:GetChildren()) do
				if m:IsA("Model") and craftOwner(m) == plr and liveCraft(m, nil) then return "ENEMY " .. fname:sub(1, 1), Color3.fromRGB(255, 160, 80) end
			end
		end
	end
	local ch = plr.Character
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if not (hum and hum.Health > 0) then return "DEAD", Color3.fromRGB(130, 120, 110) end
	return "ENEMY", Color3.fromRGB(255, 110, 95)
end

-- FLIGHT LINK (Ka52Client.simulate upvalues) --------------------------------------------------------------------------------------
local Link = { fn = nil, aim = nil, keys = nil, keep = nil, mode = nil, sess = nil, tried = -10, why = "not searched yet" }
local KEEP_TAG = "scrdsx-ap"

local function upv(i)
	local ok, v = pcall(debug.getupvalue, Link.fn, i)
	if ok then return v end
	return nil
end

local function scanSimulate(f)
	local okU, ups = pcall(debug.getupvalues, f)
	if not (okU and type(ups) == "table") then return nil end
	local r = {}
	for i, v in pairs(ups) do
		if typeof(v) == "CFrame" then
			if r.aim then return nil end -- more than one CFrame: not the function we know
			r.aim = i
		elseif type(v) == "string" and (v == "tp" or v == "pilot" or v == "gunner") then
			r.mode = i
		elseif type(v) == "table" and rawget(v, "heli") ~= nil and rawget(v, "rot") ~= nil then
			r.sess = i
		end
	end
	-- the held-key table and the "keep" table are the first two upvalues (first used at the top of simulate)
	if not (r.aim and type(ups[1]) == "table" and type(ups[2]) == "table" and rawget(ups[1], "CollectiveRate") == nil) then return nil end
	r.keys, r.keep = ups[1], ups[2] -- the tables themselves (copied upvalues: same table for the life of the script)
	return r
end

local function findLink()
	if Link.fn then return true end
	if os.clock() - Link.tried < 4 then return false end
	Link.tried = os.clock()
	if not (getgc and debug and debug.getupvalues and debug.getupvalue and debug.setupvalue and debug.info) then
		Link.why = "executor lacks getgc / debug.setupvalue"
		return false
	end
	local ok, objs = pcall(getgc, false)
	if not (ok and type(objs) == "table") then Link.why = "getgc failed"; return false end
	for _, f in ipairs(objs) do
		if type(f) == "function" and (not islclosure or islclosure(f)) then
			local okn, name = pcall(debug.info, f, "n")
			if okn and name == "simulate" then
				local oks, src = pcall(debug.info, f, "s")
				if oks and type(src) == "string" and src:find("Ka52", 1, true) then
					local r = scanSimulate(f)
					if r then
						Link.fn, Link.aim, Link.keys, Link.keep, Link.mode, Link.sess = f, r.aim, r.keys, r.keep, r.mode, r.sess
						Link.why = "linked"
						return true
					end
				end
			end
		end
	end
	Link.why = "Ka52Client.simulate not found"
	return false
end

local function linkSession()
	if Link.sess then
		local s = upv(Link.sess)
		if type(s) == "table" and rawget(s, "heli") then return s end
	end
	-- the state upvalue is nil while not flying, so its index is found the first time it is set
	local ok, ups = pcall(debug.getupvalues, Link.fn)
	if ok and type(ups) == "table" then
		for i, v in pairs(ups) do
			if type(v) == "table" and rawget(v, "heli") ~= nil and rawget(v, "rot") ~= nil then Link.sess = i; return v end
		end
	end
	return nil
end

local function debugField(name) -- the game's own "Ka52Debug" player attribute (V km/h, agl m, mode)
	local s = lp:GetAttribute("Ka52Debug")
	return type(s) == "string" and s:match(name .. "=(%S+)") or nil
end

local function viewMode()
	if Link.fn and Link.mode then
		local m = upv(Link.mode)
		if type(m) == "string" then return m end
	end
	return debugField("mode") or "tp"
end

-- CONTROLS: Direct (link) or Mouse (fallback) ----------------------------------------------------------------------------------------
local held = {}      -- keys we hold now (either way)
local function vimKey(key, down) pcall(function() VIM:SendKeyEvent(down, key, false, game) end) end

local function linkKey(key, down)
	local keys, keep = Link.keys, Link.keep
	if type(keys) ~= "table" or type(keep) ~= "table" then return false end
	if down then
		keys[key] = true; keep[key] = KEEP_TAG
	elseif keep[key] == KEEP_TAG then
		keep[key] = nil; keys[key] = nil
	end
	return true
end

local function hold(key, down)
	if (held[key] or false) == down then return end
	if not down then
		if held[key] == "link" then linkKey(key, false) else vimKey(key, false) end
		held[key] = nil
		return
	end
	if Link.fn and linkKey(key, true) then held[key] = "link" else vimKey(key, true); held[key] = "vim" end
end

local function releaseKeys()
	for k, how in pairs(held) do
		if how == "link" then linkKey(k, false) else vimKey(k, false) end
	end
	held = {}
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
local MOUSE_RAD = 0.0026

-- point the flight aim: yaw = heading, look pitch chosen so the sim's nose pitch (asin(look.Y) * 0.85) = noseCmd
local function steer(yaw, noseCmd)
	local lookPitch = math.clamp(noseCmd / 0.85, -1.2, 1.2)
	local look = CFrame.fromEulerAnglesYXZ(lookPitch, yaw, 0).LookVector
	if Link.fn then
		local ok = pcall(debug.setupvalue, Link.fn, Link.aim, CFrame.lookAt(Vector3.zero, look, Vector3.yAxis))
		if ok then
			if viewMode() == "gunner" then local s = linkSession(); if s then s.flightAim = look end end
			return "Direct"
		end
		Link.fn = nil; Link.why = "setupvalue failed, relinking"
	end
	-- Mouse: closed loop on the camera (third person follows the flight aim; gunner view freezes the flight, nothing to do)
	if viewMode() == "gunner" then return "Mouse (gunner view: flight frozen, switch view)" end
	local cam = workspace.CurrentCamera.CFrame.LookVector
	local dx = math.clamp(wrap(yawOf(cam) - yaw) / MOUSE_RAD * 0.6, -200, 200)
	local dy = math.clamp((math.asin(math.clamp(cam.Y, -1, 1)) - lookPitch) / MOUSE_RAD * 0.6, -200, 200)
	if math.abs(dx) < 0.5 then dx = 0 end
	if math.abs(dy) < 0.5 then dy = 0 end
	if (dx ~= 0 or dy ~= 0) and canMouse() then pcall(mousemoverel, dx, dy) end
	return "Mouse"
end

-- AUTOPILOT ---------------------------------------------------------------------------------------------------------------------
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = false -- water is a crash in this game: treat it as ground
local filterAt = 0
local function refreshFilter(extra)
	if os.clock() - filterAt < 1 and not extra then return end
	filterAt = os.clock()
	local list = { cur.heli }
	for _, p in ipairs(Players:GetPlayers()) do if p.Character then list[#list + 1] = p.Character end end
	for _, n in ipairs({ "Ka52FX", "Drones" }) do local f = workspace:FindFirstChild(n); if f then list[#list + 1] = f end end
	if extra then list[#list + 1] = extra end
	rayParams.FilterDescendantsInstances = list
end

local function groundY(x, z, top)
	local hit = workspace:Raycast(Vector3.new(x, top, z), Vector3.new(0, -3000, 0), rayParams)
	return hit and hit.Position.Y or nil
end

local ap = { integ = 0, lastMode = nil }
local function resetAp() ap.integ = 0 end

local LOOKAHEAD = { 0, 0.6, 1.2, 2, 3, 4.5 }

-- c = target or nil (hold position). dt = frame time.
local function fly(c, dt)
	local root = cur.root
	local pos, vel = root.Position, root.AssemblyLinearVelocity
	local nose = root.CFrame.LookVector
	local hv = Vector3.new(vel.X, 0, vel.Z)
	local noseFlat = Vector3.new(nose.X, 0, nose.Z)
	noseFlat = noseFlat.Magnitude > 0.01 and noseFlat.Unit or Vector3.new(0, 0, -1)

	-- 1) where to go: Standoff from the target on the line to it, matching its own motion
	local hdg, want, dist = noseFlat, 0, 0
	if c then
		local to = Vector3.new(c.pos.X - pos.X, 0, c.pos.Z - pos.Z)
		dist = to.Magnitude
		local u = dist > 1 and to.Unit or noseFlat
		local errM = (dist - Heli.Standoff) * SM
		local maxMs = Heli.MaxKmh / 3.6
		-- brake profile: never faster than we can stop from (2.5 m/s²), linear near the spot
		local close = math.min(maxMs, math.sqrt(2 * 2.5 * math.abs(errM)), 0.45 * math.abs(errM))
		if errM < 0 then close = -math.min(close, 12) end
		local tvel = Vector3.new(c.vel.X, 0, c.vel.Z) * SM
		local dvel = tvel + u * close
		-- far: lead-pursue along the wanted velocity; near the standoff: nose straight on the target (gun cone)
		local w = math.clamp((dist - Heli.Standoff * 1.5) / math.max(Heli.Standoff, 100), 0, 1)
		hdg = dvel.Magnitude > 3 and (u * (1 - w) + dvel.Unit * w) or u
		hdg = hdg.Magnitude > 0.01 and hdg.Unit or u
		want = math.clamp(dvel:Dot(hdg), -12, maxMs)
		-- do not charge ahead while the nose is still swinging round
		local turn = math.abs(wrap(yawOf(hdg) - yawOf(noseFlat)))
		if want > 0 then want = want * math.clamp(math.cos(turn), 0.15, 1) end
	end

	-- 2) height: CruiseAgl over the highest ground on the path ahead (roofs count), climb hard for walls in the way
	refreshFilter()
	local top = pos.Y + 600
	local hs = math.max(hv.Magnitude, 25)
	local gMax, gHere
	for i, t in ipairs(LOOKAHEAD) do
		local p = pos + hdg * hs * t
		local g = groundY(p.X, p.Z, top)
		if g then
			gMax = gMax and math.max(gMax, g) or g
			if i == 1 then gHere = g end
		end
	end
	local wall = hv.Magnitude > 8 and workspace:Raycast(pos, hv.Unit * math.clamp(hv.Magnitude * 3, 120, 700), rayParams)
	local wantY = (gMax or (pos.Y - GEAR - Heli.CruiseAgl / SM)) + GEAR + Heli.CruiseAgl / SM
	if wall then wantY = math.max(wantY, wall.Position.Y + GEAR + 60); want = math.min(want, 8) end
	local agl = gHere and (pos.Y - GEAR - gHere) * SM or (tonumber(debugField("agl")) or Heli.CruiseAgl)

	-- 3) speed through nose pitch: PI on forward speed (nose down = faster)
	local have = hv:Dot(hdg) * SM
	local e = want - have
	ap.integ = math.clamp(ap.integ + e * dt, -40, 40)
	local nosePitch = math.clamp(-(0.032 * e + 0.007 * ap.integ), -MAX_PITCH, MAX_UP)
	local how = steer(yawOf(hdg), nosePitch)

	-- 4) collective: bang-bang W / S on vertical speed, AltHold (the game's) holds it whenever both are up
	local errAlt = (wantY - pos.Y) * SM
	local vz = vel.Y * SM
	local vzWant = math.clamp(errAlt * 0.5, -Heli.Sink, Heli.Climb)
	local up, down = false, false
	if math.abs(errAlt) > 2.5 or math.abs(vz) > 1.5 then
		up = vz < vzWant - 0.6
		down = vz > vzWant + 0.6
	end
	if agl < 8 and vz < -2 then up, down = true, false end -- about to touch down: pull up whatever the plan says
	hold(Enum.KeyCode.W, up)
	hold(Enum.KeyCode.S, down and not up)

	Heli.APInfo = ("AP %s: %s%d km/h (want %d), agl %d m (%+d to go)%s"):format(how,
		c and ("%d st to target, "):format(dist) or "holding, ",
		have * 3.6, want * 3.6, agl, errAlt, wall and ", WALL AHEAD" or "")
end

-- AUTO FIRE ---------------------------------------------------------------------------------------------------------------------
local gunOn, lastIgla, lastAtgm = false, 0, 0
local function setGun(on)
	if gunOn == on or not remote then return end
	gunOn = on
	pcall(function() remote:FireServer("Gun", on) end)
end

local sightParams = RaycastParams.new()
sightParams.FilterType = Enum.RaycastFilterType.Exclude
local function inSight(from, c)
	sightParams.FilterDescendantsInstances = { cur.heli, c.key }
	return workspace:Raycast(from, c.pos - from, sightParams) == nil
end

-- the 2A42 muzzle: Root's "Gun" attachment (what the game's tracers start from), else the Root itself
local function gunOrigin()
	local root = cur.root
	local g = root and root:FindFirstChild("Gun")
	if g and g:IsA("Attachment") then return root.CFrame * g.Position end
	return root and root.Position
end

local function autoFire(c)
	local root = cur.root
	local heli = cur.heli
	local o = gunOrigin()
	local dist = (c.pos - o).Magnitude
	local dir = intercept(o, root.AssemblyLinearVelocity, c, GUN_SPEED)
	local inCone = dir:Dot(root.CFrame.LookVector) >= Heli.GunCone
	local sight = inSight(o, c)
	local reloading = (heli:GetAttribute("GunReloadUntil") or 0) > workspace:GetServerTimeNow()
	setGun(Heli.AutoGun and inCone and sight and dist <= Heli.GunRange and not reloading and (heli:GetAttribute("AmmoGUN") or 0) > 0)
	local now = os.clock()
	if Heli.AutoIgla and c.air and sight and dist <= IGLA_RANGE and dist > 60 and now - lastIgla > 2.5 and (heli:GetAttribute("AmmoIGLA") or 0) > 0 then
		lastIgla = now
		pcall(function() remote:FireServer("Fire", "IGLA", nil, c.key) end)
	end
	if Heli.AutoAtgm and not c.air and inCone and sight and dist <= 4000 and now - lastAtgm > 1.5 and (heli:GetAttribute("AmmoATGM") or 0) > 0 then
		lastAtgm = now
		pcall(function() remote:FireServer("Fire", "ATGM", intercept(root.Position, root.AssemblyLinearVelocity, c, ATGM_SPEED)) end)
	end
end

local function stopAll()
	setGun(false)
	releaseKeys()
	resetAp()
end

local function step(dt)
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
	if Heli.Autopilot then findLink() end
	local cam = workspace.CurrentCamera
	local origin, look = cam.CFrame.Position, cam.CFrame.LookVector
	local locked
	local forced = Heli.Forced
	if forced and not forced.Parent then forced = nil; Heli.Forced = nil end
	local list = candidates(heli)
	if forced then
		forcePick = false
		locked = forcedEntry(forced, heli)
		Heli.Target = locked and locked.key or nil
	else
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
	end
	showTarget(locked and locked.key)
	cur.target = locked

	if Heli.Autopilot then fly(locked, dt) else releaseKeys(); resetAp(); Heli.APInfo = nil end
	if not locked then
		setGun(false)
		local why = forced and (forced.DisplayName .. ((lp.Team and forced.Team == lp.Team) and " is on your team" or " is dead / respawning"))
		Heli.Info = (why and ("waiting: " .. why) or ("in Ka-52, %d enemies in range, no target"):format(#list))
			.. (Heli.APInfo and ("\n" .. Heli.APInfo) or "")
		return
	end
	autoFire(locked)
	local o = gunOrigin()
	local dist = (locked.pos - o).Magnitude
	local nose = cur.root.CFrame.LookVector
	local off = angleTo(nose, locked.pos - o)
	local inCone = nose:Dot((locked.pos - o).Unit) >= Heli.GunCone
	Heli.Info = ("-> %s%s%s  %d st  %.0f° off nose%s%s%s"):format(locked.name, locked.air and " [air]" or "", forced and " [picked]" or "",
		dist, off, inCone and "" or "  TURN TOWARD IT", gunOn and "  FIRING" or "",
		Heli.APInfo and ("\n" .. Heli.APInfo) or "")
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
				-- rounds leave the Gun attachment, not the sight: aim from there
				local dir = aimFrom(gunOrigin() or a[2].ao, GUN_SPEED)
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

function Heli.LinkInfo()
	if Link.fn then return "Direct (linked to the flight sim)" end
	return "Mouse fallback: " .. Link.why
end

-- one frame before the game's Ka52Flight (Camera - 1), so simulate reads this frame's controls
local BIND = "ScrdsxKa52AP"
local bound = false
function Heli.Start()
	if bound then return end
	local ok, hooked_ = pcall(hook)
	Heli.HookFailed = not (ok and hooked_)
	bound = true
	RunService:BindToRenderStep(BIND, Enum.RenderPriority.Camera.Value - 2, function(dt)
		local ok2, err = pcall(step, math.min(dt, 0.1))
		if not ok2 and Heli.Info ~= "error" then Heli.Info = "error"; warn("[ka52] " .. tostring(err)) end
	end)
end

function Heli.Destroy()
	Heli.Enabled = false
	pcall(stopAll)
	cur.target = nil
	if bound then pcall(function() RunService:UnbindFromRenderStep(BIND) end); bound = false end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Heli
