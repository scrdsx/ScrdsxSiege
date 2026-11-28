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
	Target = nil, Info = "off",
}
Heli.TargetModes = { "Both", "Players", "Aircraft" }
Heli.AimParts = { "Torso", "Head" }

local GUN_SPEED, ATGM_SPEED = 1960, 1200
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

local function step()
	cur.target = nil
	local heli = Heli.Enabled and myHeli()
	cur.heli = heli or nil
	cur.root = heli and (heli:FindFirstChild("Root") or heli.PrimaryPart) or nil
	if not (heli and cur.root) then
		Heli.Target = nil
		showTarget(nil)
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
	elseif not locked and Heli.AutoAcquire then
		local c = pick(origin, look, list, false)
		if c then locked = c; Heli.Target = c.key end
	end
	showTarget(locked and locked.key)
	if not locked then Heli.Info = ("in Ka-52, %d enemies, no target"):format(#list); return end
	cur.target = locked
	local dist = (locked.pos - cur.root.Position).Magnitude
	local nose = cur.root.CFrame.LookVector
	local off = angleTo(nose, locked.pos - cur.root.Position)
	local inCone = nose:Dot((locked.pos - cur.root.Position).Unit) >= Heli.GunCone
	Heli.Info = ("-> %s%s  %d st  %.0f° off nose%s"):format(locked.name, locked.air and " (air)" or "", dist, off,
		inCone and "" or "  TURN TOWARD IT")
end

-- THE HOOK ----------------------------------------------------------------------------------------------------------------------
local remote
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
	cur.target = nil
	if beat then beat:Disconnect(); beat = nil end
	if hl then pcall(function() hl:Destroy() end); hl = nil end
end

return Heli
