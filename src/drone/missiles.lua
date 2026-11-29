-- Missile tracker: every server-side missile the game streams to clients, with a velocity estimate, for the dodge.
-- What the drone dump (drone_report, 2026-11-28) showed:
--   ReplicatedStorage.MissileVisuals.Stream       ("Start", {id=, kind="S300", pose=CFrame, owner=, born=, ...}) / ("Finish", id)
--   ReplicatedStorage.MissileVisuals.StreamFast   ({ {id, CFrame, power, serverTime}, ... })  ~25 Hz, one entry per missile
-- Su-27 R-27ER / R-73 do NOT use MissileVisuals: they come through Su27System.Remote (see hook below).
local RS = game:GetService("ReplicatedStorage")

local Missiles = { List = {}, Unknown = {} } -- List[id] = { pos, vel, kind, seen }
local conns = {}

local function track(id, pos, t)
	if id == nil or typeof(pos) ~= "Vector3" then return end
	t = t or os.clock()
	local m = Missiles.List[id]
	if not m then
		m = { pos = pos, vel = Vector3.zero, kind = "?", t = t }
		Missiles.List[id] = m
	else
		local dt = t - m.t
		if dt > 1e-3 then
			local v = (pos - m.pos) / dt
			if v.Magnitude < 5000 then m.vel = m.vel.Magnitude > 0 and m.vel:Lerp(v, 0.6) or v end
		end
		m.pos, m.t = pos, t
	end
	m.seen = os.clock()
	return m
end

local function posOf(v)
	if typeof(v) == "CFrame" then return v.Position end
	if typeof(v) == "Vector3" then return v end
	return nil
end

local function hook()
	local mv = RS:FindFirstChild("MissileVisuals")
	local fast = mv and mv:FindFirstChild("StreamFast")
	local slow = mv and mv:FindFirstChild("Stream")
	if fast then
		conns[#conns + 1] = fast.OnClientEvent:Connect(function(batch)
			if type(batch) ~= "table" then return end
			for _, e in ipairs(batch) do
				if type(e) == "table" then
					-- server time (e[4]) keeps the velocity right even when packets bunch up
					local m = track(e[1], posOf(e[2]), type(e[4]) == "number" and e[4] or nil)
					if m and typeof(e[2]) == "CFrame" then m.look = e[2].LookVector end
				end
			end
		end)
	end
	if slow then
		conns[#conns + 1] = slow.OnClientEvent:Connect(function(what, data)
			if what == "Start" and type(data) == "table" then
				local m = track(data.id, posOf(data.pose), type(data.time) == "number" and data.time or nil)
				if m then m.kind = tostring(data.kind or "?"); m.owner = data.owner end
			elseif what == "Finish" then
				Missiles.List[data] = nil
			end
		end)
	end
	-- Su-27 missiles (missile_probe 2026-11-28 + decompiled Su27System.MissileFX):
	--   Remote("MissileStart", id, "RADAR"|"IR", launchCF, launchVel, targetModel, jetRoot) / ("MissileEnd", id, pos, hit)
	--   no position stream: every client simulates the flight in MissileFX (state via MissileFX.Get(id): pos, dir, vel, speed)
	--   guidance = lead pursuit on targetModel (pivot + PrimaryPart velocity * clamp(dist/speed, 0, 3)), turn-rate limited
	local su = RS:FindFirstChild("Su27System")
	local remote = su and su:FindFirstChild("Remote")
	if remote then
		local fxMod = su:FindFirstChild("MissileFX")
		local okFx, fx = pcall(require, fxMod)
		Missiles.Fx = okFx and type(fx) == "table" and fx or nil
		local specs = {}
		local okCfg, cfg = pcall(require, su:FindFirstChild("Config"))
		if okCfg and type(cfg) == "table" and type(cfg.Missiles) == "table" then
			for _, s in pairs(cfg.Missiles) do if type(s) == "table" and s.Key then specs[s.Key] = s end end
		end
		conns[#conns + 1] = remote.OnClientEvent:Connect(function(name, id, kind, cf, v, target)
			if name == "MissileStart" and typeof(cf) == "CFrame" and typeof(v) == "Vector3" then
				local s = specs[kind] or {}
				Missiles.List[id] = {
					pos = cf.Position, vel = v, t = os.clock(), seen = os.clock(), born = os.clock(), su27 = true,
					kind = kind == "RADAR" and "R-27ER" or kind == "IR" and "R-73" or tostring(kind),
					target = typeof(target) == "Instance" and target or nil,
					turn = tonumber(s.Turn), maxSpeed = tonumber(s.Speed), fuse = tonumber(s.Fuse),
				}
			elseif name == "MissileEnd" then
				Missiles.List[id] = nil
			elseif type(name) == "string" and name ~= "BombStart" and name ~= "BombEnd" and name ~= "Tracer" then
				Missiles.Unknown[name] = (Missiles.Unknown[name] or 0) + 1
			end
		end)
	end
end

-- Ka-52 missiles (decompiled Ka52Client OnClientEvent, 2026-11-29): Remote("Missile", id, kind, launchCF, launchVel, carrierHeli)
-- ("Track", id, pos, dir) server corrections, ("MissileEnd", id, pos). Kinds IGLA / ATGM / ROCKET (rockets are not homing).
local function hookKa52()
	local ka = RS:FindFirstChild("Ka52System")
	local remote = ka and ka:FindFirstChild("Remote")
	if not remote then return end
	local SPEED = { IGLA = 1250, ATGM = 1200 }
	conns[#conns + 1] = remote.OnClientEvent:Connect(function(name, id, a, b, c, d)
		if name == "Missile" and typeof(b) == "CFrame" and SPEED[a] then
			Missiles.List[id] = {
				pos = b.Position, vel = typeof(c) == "Vector3" and c.Magnitude > 50 and c or b.LookVector * SPEED[a],
				t = os.clock(), seen = os.clock(), born = os.clock(), ka52 = true, kind = a == "IGLA" and "Igla" or "Vikhr",
				carrier = typeof(d) == "Instance" and d or nil,
			}
		elseif name == "Track" and Missiles.List[id] and Missiles.List[id].ka52 then
			local m = Missiles.List[id]
			m.pos = posOf(a) or m.pos
			if typeof(b) == "Vector3" and b.Magnitude > 0 then m.vel = b.Unit * math.max(m.vel.Magnitude, 1250) end
			m.t, m.seen = os.clock(), os.clock()
		elseif name == "MissileEnd" then
			Missiles.List[id] = nil
		end
	end)
end

-- Su-27 missiles: read the game's own client sim each frame; if it is not there, coast on the last velocity
local function refreshSu27(m, id, now)
	local st = Missiles.Fx and Missiles.Fx.Get and select(2, pcall(Missiles.Fx.Get, id))
	if type(st) == "table" and typeof(st.pos) == "Vector3" then
		m.pos = st.pos
		if typeof(st.vel) == "Vector3" then m.vel = st.vel end
	else
		m.pos = m.pos + m.vel * (now - m.t)
	end
	m.t, m.seen = now, now
end

-- the most urgent missile coming at pos (moving at myVel): returns m, timeToClosest, missDistance
-- threat = closing, homing on us, and closest approach within `horizon` seconds. A Su-27 missile counts only when its target
-- is myDrone (we know who it is chasing); the rest are judged by where their nose points.
-- myDrone: the model, or a function(targetModel) -> bool (the heli uses that: the game also aims at a proxy model)
function Missiles.Threat(pos, myVel, horizon, myDrone)
	local now = os.clock()
	local best, bestT, bestMiss
	for id, m in pairs(Missiles.List) do
		if m.su27 then
			refreshSu27(m, id, now)
			if now - m.born > 15 then Missiles.List[id] = nil end -- MissileEnd missed (Life is 7-11 s)
		end
		local mine = m.target and (type(myDrone) == "function" and myDrone(m.target) or m.target == myDrone)
		if m.ka52 and now - m.born > 10 then
			Missiles.List[id] = nil -- MissileEnd missed (Igla Life 7 s, Vikhr 9 s)
		elseif m.ka52 and now - m.seen > 0.05 then
			m.pos = m.pos + m.vel * (now - m.t); m.t, m.seen = now, now -- coast between Track updates
		end
		if m.su27 and not mine then
			-- chasing someone else: ignore (still listed in the count)
		elseif now - m.seen > 1.5 then
			Missiles.List[id] = nil -- stopped streaming: gone
		elseif m.vel.Magnitude > 30 then
			local rel = pos - m.pos
			local vr = m.vel - myVel
			local vr2 = vr:Dot(vr)
			if rel.Magnitude > 1 and vr2 > 1 and vr:Dot(rel) > 0 then
				local t = rel:Dot(vr) / vr2
				local miss = (rel - vr * t).Magnitude
				local nose = m.vel.Unit:Dot(rel.Unit)
				-- once flagged, keep it while it is still roughly coming our way: a missile leading a beaming drone points at
				-- the intercept point, well off our position, and dropping it mid-dodge would fly us straight back into it
				local homing = m.su27 or (m.ka52 and nose > 0.6) or nose > 0.82 or miss < 40 or (m.flagged and nose > 0.3)
				if t <= horizon and homing and (not bestT or t < bestT) then
					best, bestT, bestMiss = m, t, miss
				end
			end
		end
	end
	if best then best.flagged = true end
	return best, bestT, bestMiss
end

function Missiles.Count()
	local n = 0
	for _ in pairs(Missiles.List) do n = n + 1 end
	return n
end

function Missiles.Start()
	if #conns == 0 then pcall(hook); pcall(hookKa52) end
end

function Missiles.Destroy()
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	conns = {}
	Missiles.List = {}
end

return Missiles
