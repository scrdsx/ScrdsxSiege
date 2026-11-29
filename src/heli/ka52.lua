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
local Missiles = __import("drone/missiles")

local Heli = {
	Enabled = false, AutoAcquire = true, Targets = "Both", AimAt = "Torso", Lead = true,
	Fov = 45, Range = 5000, GunCone = 0.7, IglaOverride = true, Highlight = true,
	-- auto fire: cannon while the target is in the gun cone, in range and in sight; Igla at aircraft; Vikhr optional
	AutoGun = true, GunRange = 2500, AutoIgla = true, AutoAtgm = false,
	-- autopilot: flies to Standoff from the target with the nose on it, CruiseAgl over the highest ground ahead
	Autopilot = false, Standoff = 700, CruiseAgl = 45, MaxKmh = 280, Climb = 12, Sink = 7,
	APGunner = true,  -- the autopilot switches to gunner view: the real gun stays locked on while it flies
	APFire = true,    -- the autopilot fires (cannon / Igla / Vikhr settings of the aim card) even when that card is off
	AimLock = true,   -- gunner view: point the real gunner aim at the target (exact, tracers included)
	-- auto flares: any missile homing on us (SAMs, Su-27 R-27ER / R-73, enemy Ka-52 Iglas) within FlareLead seconds
	AutoFlares = false, FlareLead = 2.5, FlaresPerMissile = 3, FlareGap = 0.35,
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
						list[#list + 1] = { key = m, pos = p.Position, vel = p.AssemblyLinearVelocity, air = true, plr = owner, jet = fname == "Jets",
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

-- the autopilot hunts at any range, but only what a Ka-52 can get to: nothing more than 2000 st above us,
-- and jets only once they are close (a Su-27 at 30000 st was the pick before)
local function reachable(c, origin)
	if not Heli.Autopilot then return true end
	if c.pos.Y - origin.Y > 2000 then return false end
	if c.jet and (c.pos - origin).Magnitude > Heli.GunRange * 1.5 then return false end
	return true
end
Heli.Reachable = reachable

local function pick(origin, look, list, ignoreFov)
	local best, bestScore
	for _, c in ipairs(list) do
		local d = c.pos - origin
		local dist = d.Magnitude
		if dist > 20 and (dist <= Heli.Range or Heli.Autopilot) and reachable(c, origin) then
			local ang = angleTo(look, d)
			if ignoreFov or ang <= Heli.Fov then
				local score = (ignoreFov and Heli.Autopilot) and dist or (ang + dist * 0.002)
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

-- FLIGHT LINK (Ka52Client locals) -------------------------------------------------------------------------------------------------
-- One getgc pass finds three local functions of Ka52Client by debug name + source:
--   guideATGM: its upvalues are exactly (state, view mode, gunner aim CFrame, flight aim CFrame) -> we read / write those
--   simulate:  upvalues 1 / 2 = held-key table / keep table (a key stays held while keep[key] is set, no real key needed)
--   onAction:  the game's key handler; called with a fake input for T (gunner view) and F (flare), same as pressing the key
local Link = { guide = nil, keys = nil, keep = nil, action = nil, tried = -10, why = "not searched yet", counts = "" }
local KEEP_TAG = "scrdsx-ap"
local MODES = { tp = true, pilot = true, gunner = true }
local UP_STATE, UP_MODE, UP_GUN, UP_AIM = 1, 2, 3, 4

local function gup(i)
	if not Link.guide then return nil end
	local ok, v = pcall(debug.getupvalue, Link.guide, i)
	if ok then return v end
	return nil
end
local function gset(i, v)
	if not Link.guide then return false end
	local ok = pcall(debug.setupvalue, Link.guide, i, v)
	if not ok then Link.guide = nil; Link.why = "setupvalue failed, searching again" end
	return ok
end

local function guideOk(f)
	local ok1, mode = pcall(debug.getupvalue, f, UP_MODE)
	local ok2, gun = pcall(debug.getupvalue, f, UP_GUN)
	local ok3, aim = pcall(debug.getupvalue, f, UP_AIM)
	return ok1 and ok2 and ok3 and type(mode) == "string" and MODES[mode] and typeof(gun) == "CFrame" and typeof(aim) == "CFrame"
end

local function simOk(f)
	local ok1, a = pcall(debug.getupvalue, f, 1)
	local ok2, b = pcall(debug.getupvalue, f, 2)
	return ok1 and ok2 and type(a) == "table" and type(b) == "table" and rawget(a, "CollectiveRate") == nil and a ~= b
end

local function findLink()
	if Link.guide then return true end
	if os.clock() - Link.tried < 4 then return false end
	Link.tried = os.clock()
	if not (getgc and debug and debug.getupvalue and debug.setupvalue and debug.info) then
		Link.why = "executor lacks getgc / debug.getupvalue / debug.setupvalue"
		return false
	end
	local ok, objs = pcall(getgc, false)
	if not (ok and type(objs) == "table") then Link.why = "getgc failed"; return false end
	local want = { guideATGM = true, simulate = true, onAction = true }
	local named, fromKa = {}, {}
	for _, f in ipairs(objs) do
		if type(f) == "function" then
			local okn, name = pcall(debug.info, f, "n")
			if okn and (want[name] or name == "" or name == nil) then
				if name and name ~= "" then named[name] = (named[name] or 0) + 1 end
				local oks, src = pcall(debug.info, f, "s")
				if oks and type(src) == "string" and src:find("Ka52Client", 1, true) then
					local key = (name and name ~= "") and name or "anon"
					fromKa[key] = fromKa[key] or {}
					table.insert(fromKa[key], f)
				end
			end
		end
	end
	Link.counts = ("getgc %d | guideATGM %d/%d, simulate %d/%d, onAction %d/%d (Ka52 / any)"):format(#objs,
		#(fromKa.guideATGM or {}), named.guideATGM or 0, #(fromKa.simulate or {}), named.simulate or 0, #(fromKa.onAction or {}), named.onAction or 0)
	-- several copies can sit in the GC (old script runs): take the live one, i.e. the one holding the flying state
	local guide
	for _, f in ipairs(fromKa.guideATGM or {}) do
		if guideOk(f) then
			local okS, st = pcall(debug.getupvalue, f, UP_STATE)
			if not guide or (okS and st ~= nil) then guide = f end
		end
	end
	for _, f in ipairs(fromKa.simulate or {}) do
		if simOk(f) then Link.keys, Link.keep = debug.getupvalue(f, 1), debug.getupvalue(f, 2) end
		local ups, n = {}, 0
		for i = 1, 60 do
			local okU, v = pcall(debug.getupvalue, f, i)
			if not okU then break end
			ups[i] = v; n = i
		end
		for i = 1, n - 3 do
			if typeof(ups[i]) == "RaycastParams" and type(ups[i + 1]) == "number" and type(ups[i + 2]) == "boolean" and type(ups[i + 3]) == "number" then
				Link.sim, Link.coll, Link.hoverHold, Link.lastKey, Link.ray = f, i + 1, i + 2, i + 3, ups[i]
			end
		end
		for i = 1, n do
			local v = ups[i]
			if type(v) == "table" then
				if rawget(v, "CollectiveRate") then Link.cfg = v end
				if type(rawget(v, "CollectiveFor")) == "function" and type(rawget(v, "Prepare")) == "function" then Link.flight = v end
			end
		end
	end
	Link.action = (fromKa.onAction or {})[1]
	if not guide then Link.why = "guideATGM not found (" .. Link.counts .. ")"; return false end
	Link.guide = guide
	-- Every closure keeps its own reference to a captured local. Some executors' debug.setupvalue replaces the value in
	-- that one closure only (diag 0.1.14: we wrote collective 0.25, the game still reported 1.00), so each variable is
	-- written into every closure that uses it. Indices from the decompiled upvalue lists (simulate's matched: coll@9).
	Link.slots = { aim = {}, gun = {}, coll = {}, hover = {}, lastKey = {} }
	local function slot(name, f, i, kind)
		local okV, v = pcall(debug.getupvalue, f, i)
		if okV and (typeof(v) == kind or type(v) == kind) then table.insert(Link.slots[name], { f, i }) end
	end
	slot("aim", guide, UP_AIM, "CFrame"); slot("gun", guide, UP_GUN, "CFrame")
	if Link.sim then
		slot("aim", Link.sim, 20, "CFrame")
		slot("coll", Link.sim, Link.coll, "number"); slot("hover", Link.sim, Link.hoverHold, "boolean"); slot("lastKey", Link.sim, Link.lastKey, "number")
		for _, f in ipairs(fromKa.anon or {}) do
			local okS, v5 = pcall(debug.getupvalue, f, 5)
			local okM, v21 = pcall(debug.getupvalue, f, 21)
			if okS and v5 == Link.sim and okM and type(v21) == "string" and MODES[v21] then
				Link.render = f
				slot("gun", f, 24, "CFrame"); slot("aim", f, 25, "CFrame"); slot("coll", f, 44, "number")
				break
			end
		end
	end
	Link.counts = Link.counts .. (" | anon %d, render %s"):format(#(fromKa.anon or {}), tostring(Link.render ~= nil))
	Link.why = "linked"
	return true
end

local function bad(v)
	if type(v) == "number" then return v ~= v or v == math.huge or v == -math.huge end
	if typeof(v) == "CFrame" then local l = v.LookVector; return l.X ~= l.X or l.Y ~= l.Y or l.Z ~= l.Z end
	if typeof(v) == "Vector3" then return v.X ~= v.X or v.Y ~= v.Y or v.Z ~= v.Z end
	return false
end

-- write one game variable into every closure that holds it; never write NaN
local function setShared(name, v)
	if bad(v) or not (Link.slots and Link.slots[name]) then return false end
	local any = false
	for _, sl in ipairs(Link.slots[name]) do
		if pcall(debug.setupvalue, sl[1], sl[2], v) then any = true end
	end
	return any
end

-- what each copy holds right now (diagnostics: do the copies agree?)
local function readShared(name)
	local out = {}
	for _, sl in ipairs((Link.slots and Link.slots[name]) or {}) do
		local ok, v = pcall(debug.getupvalue, sl[1], sl[2])
		if typeof(v) == "CFrame" then v = ("yaw %.0f pitch %.0f"):format(math.deg(math.atan2(-v.LookVector.X, -v.LookVector.Z)), math.deg(math.asin(math.clamp(v.LookVector.Y, -1, 1))))
		elseif type(v) == "number" then v = ("%.3f"):format(v) end
		out[#out + 1] = ok and tostring(v) or "?"
	end
	return table.concat(out, " / ")
end

-- while the autopilot is off, keep every copy equal to the one the game itself updates (mouse -> render step's aim,
-- collective -> simulate's), so the player's own controls still reach the sim after we wrote into it
local function syncIdle()
	if not Link.slots then return end
	local function copy(name, owner)
		if not owner then return end
		for _, sl in ipairs(Link.slots[name]) do
			if sl[1] == owner then
				local ok, v = pcall(debug.getupvalue, sl[1], sl[2])
				if ok and v ~= nil then setShared(name, v) end
				return
			end
		end
	end
	copy("aim", Link.render); copy("gun", Link.render); copy("coll", Link.sim)
end

local function debugField(name) -- the game's own "Ka52Debug" player attribute (V km/h, agl m, mode)
	local s = lp:GetAttribute("Ka52Debug")
	return type(s) == "string" and s:match(name .. "=(%S+)") or nil
end

local function viewMode()
	local m = gup(UP_MODE)
	if type(m) == "string" then return m end
	return debugField("mode") or "tp"
end

local function linkSession()
	local s = gup(UP_STATE)
	return type(s) == "table" and s or nil
end

-- press a game key once: through the game's own handler when linked, else a virtual key press
local function tapKey(key)
	if Link.action and linkSession() then
		local ok = pcall(Link.action, nil, Enum.UserInputState.Begin, { KeyCode = key, UserInputType = Enum.UserInputType.Keyboard })
		pcall(Link.action, nil, Enum.UserInputState.End, { KeyCode = key, UserInputType = Enum.UserInputType.Keyboard })
		if ok then return true end
	end
	pcall(function() VIM:SendKeyEvent(true, key, false, game) end)
	task.delay(0.05, function() pcall(function() VIM:SendKeyEvent(false, key, false, game) end) end)
	return false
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
	if linkKey(key, true) then held[key] = "link" else vimKey(key, true); held[key] = "vim" end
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
local ap = { integ = 0, coll = nil }

-- point the flight aim: yaw = heading, look pitch chosen so the sim's nose pitch (asin(look.Y) * 0.85) = noseCmd
local function steer(yaw, noseCmd)
	local lookPitch = math.clamp(noseCmd / 0.85, -1.2, 1.2)
	local look = CFrame.fromEulerAnglesYXZ(lookPitch, yaw, 0).LookVector
	if yaw ~= yaw or noseCmd ~= noseCmd then return "skipped (NaN)" end
	if Link.guide and setShared("aim", CFrame.lookAt(Vector3.zero, look, Vector3.yAxis)) then
		-- gunner view flies on state.flightAim (frozen copy of the flight aim): keep that one current too
		if viewMode() == "gunner" then local st = linkSession(); if st then st.flightAim = look end end
		return "Direct"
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

-- COLLECTIVE (direct) -------------------------------------------------------------------------------------------------------------
local function setCollective(vzWant, vz, dt)
	if not (Link.sim and Link.coll and Link.cfg and Link.flight and Link.cfg.Mass) then return false end
	local root = cur.root
	local st = linkSession() or {}
	local rot = root.CFrame.Rotation
	local rho = 1.225
	if type(Link.cfg.Density) == "function" then
		local okD, d = pcall(Link.cfg.Density, root.Position.Y * SM)
		if okD and type(d) == "number" then rho = d end
	end
	local sc = { rot = rot, v = root.AssemblyLinearVelocity * SM, rho = rho, rpm = math.max(tonumber(st.rpm) or 1, 0.3) }
	if not pcall(Link.flight.Prepare, Link.cfg, sc) then return false end
	local accel = math.clamp((vzWant - vz) * 1.5, -6, 8)
	local thrust = Link.cfg.Mass * (9.81 + accel) / math.max(rot.UpVector.Y, 0.5)
	local ok, c = pcall(Link.flight.CollectiveFor, Link.cfg, st, sc, thrust)
	if not (ok and type(c) == "number" and c == c) then return false end
	-- never more pitch than the rotor speed can carry: 25 % below 80 % RPM, full from 95 %
	local rpm = tonumber(st.rpm) or 1
	local cap = 0.25 + 0.75 * math.clamp((rpm - 0.8) / 0.15, 0, 1)
	ap.droop = cap < 1
	c = math.min(c, cap)
	local okR, now = pcall(debug.getupvalue, Link.sim, Link.coll)
	now = (okR and type(now) == "number" and not bad(now)) and now or c
	local new = math.clamp(now + (c - now) * (1 - math.exp(-dt / 0.2)), 0, 1)
	if bad(new) then return false end
	local okW = setShared("coll", new)
	setShared("hover", false)
	setShared("lastKey", os.clock())
	if not okW then Link.sim = nil end
	ap.coll, ap.rpm = new, tonumber(st.rpm)
	return okW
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

local function groundY(x, z, top, low)
	local params = Link.ray or rayParams
	local hit = workspace:Raycast(Vector3.new(x, top, z), Vector3.new(0, -3000, 0), params)
		or workspace:Raycast(Vector3.new(x, low, z), Vector3.new(0, -3000, 0), params)
	return hit and hit.Position.Y or nil
end

ap.integ = 0
local function resetAp() ap.integ = 0 end

local LOOKAHEAD = { 0, 0.6, 1.2, 2, 3, 4.5 }

-- c = target or nil (hold position). dt = frame time.
local function fly(c, dt)
	local root = cur.root
	local pos, vel = root.Position, root.AssemblyLinearVelocity
	if bad(pos) or bad(vel) or tostring(debugField("V")) == "nan" then
		releaseKeys(); resetAp()
		Heli.APInfo = "AP stopped: the game's flight state is NaN (respawn the heli)"
		return
	end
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
	-- under us: the game's own number (state.agl, metres, same ray it crashes you with); ahead: our samples
	local st = linkSession()
	local gameAgl = (st and tonumber(st.agl)) or tonumber(debugField("agl"))
	local gHere = gameAgl and gameAgl < 5000 and (pos.Y - GEAR - gameAgl / SM) or nil
	local gMax = gHere
	for i, t in ipairs(LOOKAHEAD) do
		if i > 1 then
			local p = pos + hdg * hs * t
			local g = groundY(p.X, p.Z, top, pos.Y + 4)
			if g then gMax = gMax and math.max(gMax, g) or g end
		end
	end
	if not gHere then gHere = groundY(pos.X, pos.Z, top, pos.Y + 4); gMax = gMax and gHere and math.max(gMax, gHere) or gMax or gHere end
	local wall = hv.Magnitude > 8 and workspace:Raycast(pos, hv.Unit * math.clamp(hv.Magnitude * 3, 120, 700), Link.ray or rayParams)
	local wantY = (gMax or (pos.Y - GEAR)) + GEAR + Heli.CruiseAgl / SM
	if wall then wantY = math.max(wantY, wall.Position.Y + GEAR + 60); want = math.min(want, 8) end
	local agl = gHere and (pos.Y - GEAR - gHere) * SM or 0
	-- on the ground nothing but the collective works (the sim zeroes pitch / bank): no forward speed until we are up
	local grounded = agl < 3
	if grounded then want = 0 end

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
	if agl < 8 and vz < -2 then vzWant = math.max(vzWant, 4) end
	local direct = setCollective(vzWant, vz, dt)
	if direct then
		hold(Enum.KeyCode.W, false); hold(Enum.KeyCode.S, false)
	else
		hold(Enum.KeyCode.W, up)
		hold(Enum.KeyCode.S, down and not up)
	end
	how = how .. (direct and (", coll %d%%, rpm %d%%%s"):format((ap.coll or 0) * 100, (ap.rpm or 0) * 100,
		ap.droop and " (rotor spooling, holding pitch down)" or "") or ", W/S keys") .. (grounded and ", LIFTING OFF" or "")

	Heli.APInfo = ("AP %s: %s%d km/h (want %d), agl %d m (%+d to go)%s"):format(how,
		c and ("%d st to target, "):format(dist) or "holding, ",
		have * 3.6, want * 3.6, agl, errAlt, wall and ", WALL AHEAD" or "")
end

-- AUTO FIRE ---------------------------------------------------------------------------------------------------------------------
local gunOn, lastIgla, lastAtgm = false, 0, 0
local heat, cooling, heatAt = 0, false, os.clock()
local function updateHeat()
	local now = os.clock()
	local dt = math.min(now - heatAt, 0.25)
	heatAt = now
	heat = gunOn and heat + dt or math.max(0, heat - dt * 0.5)
	if heat >= 4.3 then cooling = true elseif heat <= 1.5 then cooling = false end
end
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
	updateHeat()
	setGun(Heli.AutoGun and inCone and sight and dist <= Heli.GunRange and not reloading and not cooling and (heli:GetAttribute("AmmoGUN") or 0) > 0)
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

-- GUNNER AIM LOCK ---------------------------------------------------------------------------------------------------------------
-- in gunner view the game shoots along the gunner aim (its tracers too, and it sends that as ad): point it at the intercept
-- point and the real gun hits, no packet rewriting needed. The game clamps it to the turret limits after us.
local function lockGun(c)
	if not (Link.guide and c and viewMode() == "gunner") then return false end
	local o = gunOrigin()
	local dir = intercept(o, cur.root.AssemblyLinearVelocity, c, GUN_SPEED)
	if bad(dir) then return false end
	return setShared("gun", CFrame.lookAt(Vector3.zero, dir, Vector3.yAxis))
end

-- AUTO FLARES ---------------------------------------------------------------------------------------------------------------------
local lastFlare, flareNote = 0, nil
local function isMine(target)
	if typeof(target) ~= "Instance" or not cur.heli then return false end
	if target == cur.heli or target:IsDescendantOf(cur.heli) then return true end
	-- the game keeps an invisible proxy model per heli (Ka52Proxy): a missile on that proxy is on us
	if target:GetAttribute("Ka52Proxy") then
		local ok, cf = pcall(target.GetPivot, target)
		return ok and (cf.Position - cur.root.Position).Magnitude < 120
	end
	return false
end

local function flares()
	local root = cur.root
	local m, t = Missiles.Threat(root.Position, root.AssemblyLinearVelocity, Heli.FlareLead, isMine)
	if not m then flareNote = nil; return end
	local left = cur.heli:GetAttribute("Flares") or 0
	m.flares = m.flares or 0
	flareNote = ("%s in %.1f s, %d flares left"):format(m.kind or "missile", t, left)
	if left <= 0 or m.flares >= Heli.FlaresPerMissile or os.clock() - lastFlare < Heli.FlareGap then return end
	lastFlare = os.clock()
	m.flares = m.flares + 1
	-- linked: the game's own F handler (server Flare + the flare effect); else straight to the server
	if not (Link.action and linkSession() and tapKey(Enum.KeyCode.F)) and remote then
		pcall(function() remote:FireServer("Flare") end)
	end
end

-- VIEW for the autopilot: gunner view keeps the real gun on target while the flight runs on flightAim
local apSwitched = false
local lastView = 0
local function wantGunnerView(on)
	if not (Link.guide and Link.action and linkSession()) or os.clock() - lastView < 0.8 then return end
	local mode = viewMode()
	if on and mode ~= "gunner" then
		lastView = os.clock(); tapKey(Enum.KeyCode.T); apSwitched = true
	elseif not on and apSwitched and mode == "gunner" then
		lastView = os.clock(); tapKey(Enum.KeyCode.T); apSwitched = false
	elseif not on then
		apSwitched = false
	end
end

local function step(dt)
	cur.target = nil
	if not Heli.Autopilot then pcall(syncIdle) end
	local active = Heli.Enabled or Heli.Autopilot or Heli.AutoFlares
	local heli = active and myHeli()
	cur.heli = heli or nil
	cur.root = heli and (heli:FindFirstChild("Root") or heli.PrimaryPart) or nil
	if not (heli and cur.root) then
		Heli.Target = nil
		showTarget(nil)
		stopAll()
		apSwitched = false
		Heli.Info = active and "waiting for your Ka-52 (get in the pilot seat)" or "off"
		return
	end
	findLink()
	if Heli.AutoFlares then flares() else flareNote = nil end

	local hunting = Heli.Enabled or Heli.Autopilot
	local locked, forced, list = nil, Heli.Forced, {}
	if forced and not forced.Parent then forced = nil; Heli.Forced = nil end
	if hunting then
		local cam = workspace.CurrentCamera
		local origin, look = cam.CFrame.Position, cam.CFrame.LookVector
		list = candidates(heli)
		if forced then
			forcePick = false
			locked = forcedEntry(forced, heli)
			Heli.Target = locked and locked.key or nil
		else
			if Heli.Target then
				for _, c in ipairs(list) do if c.key == Heli.Target then locked = c; break end end
				-- the autopilot lets go of what it cannot reach (the jet climbed away) and hunts something else
				if locked and cur.root and not reachable(locked, cur.root.Position) then locked = nil end
				if not locked then Heli.Target = nil end
			end
			if forcePick then
				forcePick = false
				local c = pick(origin, look, list, true)
				if c then locked = c; Heli.Target = c.key end
			elseif not locked and (Heli.AutoAcquire or Heli.Autopilot) then
				-- the autopilot hunts: anyone in range, not only inside the camera cone
				local c = pick(Heli.Autopilot and cur.root.Position or origin, look, list, Heli.Autopilot)
				if c then locked = c; Heli.Target = c.key end
			end
		end
	end
	showTarget(locked and locked.key)
	cur.target = locked

	if Heli.Autopilot then
		wantGunnerView(Heli.APGunner)
		fly(locked, dt)
	else
		wantGunnerView(false)
		releaseKeys(); resetAp(); Heli.APInfo = nil
	end
	local locking = locked and Heli.AimLock and lockGun(locked)
	Heli.LastFlight = ("%s | Ka52Debug %s | %s"):format(os.date("!%H:%M:%S"), tostring(lp:GetAttribute("Ka52Debug")), tostring(Heli.APInfo))
	if Link.slots then
		Heli.LastSlots = ("aim [%s] | gun [%s] | coll [%s]"):format(readShared("aim"), readShared("gun"), readShared("coll"))
	end

	local tail = (Heli.APInfo and ("\n" .. Heli.APInfo) or "") .. (flareNote and ("\nMISSILE: " .. flareNote) or "")
	if not locked then
		setGun(false)
		local why = forced and (forced.DisplayName .. ((lp.Team and forced.Team == lp.Team) and " is on your team" or " is dead / respawning"))
		Heli.Info = (why and ("waiting: " .. why) or hunting and ("in Ka-52, %d enemies in range, no target"):format(#list) or "flares only") .. tail
		return
	end
	if Heli.Enabled or (Heli.Autopilot and Heli.APFire) then autoFire(locked) else setGun(false) end
	local o = gunOrigin()
	local dist = (locked.pos - o).Magnitude
	local nose = cur.root.CFrame.LookVector
	local off = angleTo(nose, locked.pos - o)
	local inCone = nose:Dot((locked.pos - o).Unit) >= Heli.GunCone
	Heli.Info = ("-> %s%s%s  %d st  %.0f° off nose%s%s%s%s%s"):format(locked.name, locked.air and " [air]" or "", forced and " [picked]" or "",
		dist, off, inCone and "" or "  TURN TOWARD IT", locking and "  GUN LOCKED" or "", gunOn and "  FIRING" or "",
		cooling and "  (gun cooling)" or "", tail)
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
	if not remote then return false end
	hooked = true
	local old
	old = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
		if self == remote and (Heli.Enabled or Heli.Autopilot) and not checkcaller() and getnamecallmethod() == "FireServer" then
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
	if not (c and c.air and cur.heli and remote) then return "no air target" end
	if (cur.heli:GetAttribute("AmmoIGLA") or 0) <= 0 then return "no Igla left" end
	if (c.pos - cur.root.Position).Magnitude > IGLA_RANGE then return "out of Igla range" end
	remote:FireServer("Fire", "IGLA", nil, c.key)
	return "Igla away at " .. c.name
end

function Heli.LinkInfo()
	if Link.guide then
		return "Direct (linked)" .. (Link.sim and Link.cfg and Link.flight and ", collective direct" or Link.keys and ", W/S via key table" or ", W/S by virtual keys")
			.. (Link.action and "" or ", no key handler")
	end
	return "Mouse fallback: " .. Link.why
end

function Heli.MissileInfo()
	return ("%d in the air%s"):format(Missiles.Count(), flareNote and ("  |  " .. flareNote) or "")
end

-- everything needed to tell why something does not work, for the clipboard
function Heli.Diag()
	local function yn(v) return v and "y" or "n" end
	local heli = myHeli()
	local exec = "?"
	if identifyexecutor then local ok, n = pcall(identifyexecutor); if ok then exec = tostring(n) end end
	local lines = {
		"Scrdsx Siege Ka-52 diag " .. os.date("!%Y-%m-%d %H:%M:%S") .. " UTC",
		"executor: " .. exec,
		("fns: getgc=%s hookmetamethod=%s mousemoverel=%s debug.getupvalue=%s debug.setupvalue=%s"):format(yn(getgc), yn(hookmetamethod),
			yn(mousemoverel), yn(debug and debug.getupvalue), yn(debug and debug.setupvalue)),
		("cards: aim=%s autopilot=%s flares=%s | hook=%s remote=%s"):format(tostring(Heli.Enabled), tostring(Heli.Autopilot),
			tostring(Heli.AutoFlares), tostring(hooked), tostring(remote ~= nil)),
		"link: " .. Heli.LinkInfo() .. " | " .. Link.counts,
		("heli: %s | Ka52Debug: %s | FlyingKA52: %s"):format(heli and heli:GetFullName() or "none", tostring(lp:GetAttribute("Ka52Debug")),
			tostring(lp:GetAttribute("FlyingKA52"))),
		("view: %s | state: %s | keys: %s | sim: %s coll@%s cfg %s flight %s | coll now %s | heat %.1f"):format(viewMode(), tostring(linkSession() ~= nil),
			tostring(Link.keys ~= nil), tostring(Link.sim ~= nil), tostring(Link.coll), tostring(Link.cfg ~= nil), tostring(Link.flight ~= nil),
			tostring(ap.coll), heat),
		"target: " .. (cur.target and cur.target.name or "none") .. " | missiles: " .. Missiles.Count(),
		"info: " .. tostring(Heli.Info),
		"last error: " .. tostring(Heli.LastError),
		"last in flight: " .. tostring(Heli.LastFlight),
		"slots then: " .. tostring(Heli.LastSlots),
		"slots now: " .. (Link.slots and ("aim [%s] | gun [%s] | coll [%s]"):format(readShared("aim"), readShared("gun"), readShared("coll")) or "none"),
	}
	return table.concat(lines, "\n")
end

-- one priority before the game's Ka52Flight (Camera - 1), so simulate reads this frame's controls
local BIND = "ScrdsxKa52AP"
local bound = false
function Heli.Start()
	if bound then return end
	local ka = RS:FindFirstChild("Ka52System")
	remote = ka and ka:FindFirstChild("Remote")
	local ok, hooked_ = pcall(hook)
	Heli.HookFailed = not (ok and hooked_)
	Missiles.Start()
	bound = true
	RunService:BindToRenderStep(BIND, Enum.RenderPriority.Camera.Value - 2, function(dt)
		local ok2, err = pcall(step, math.min(dt, 0.1))
		if not ok2 then
			local e = tostring(err)
			if Heli.LastError ~= e then warn("[ka52] " .. e) end
			Heli.LastError = e
			Heli.Info = "error: " .. e
		end
	end)
end

function Heli.Destroy()
	Heli.Enabled, Heli.Autopilot, Heli.AutoFlares = false, false, false
	pcall(stopAll)
	cur.target = nil
	if bound then pcall(function() RunService:UnbindFromRenderStep(BIND) end); bound = false end
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Heli
