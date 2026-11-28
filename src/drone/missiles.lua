-- Missile tracker: every server-side missile the game streams to clients, with a velocity estimate, for the dodge.
-- What the drone dump (drone_report, 2026-11-28) showed:
--   ReplicatedStorage.MissileVisuals.Stream       ("Start", {id=, kind="S300", pose=CFrame, owner=, born=, ...}) / ("Finish", id)
--   ReplicatedStorage.MissileVisuals.StreamFast   ({ {id, CFrame, power, serverTime}, ... })  ~25 Hz, one entry per missile
--   workspace.Su27Missiles                        folder (empty in the dump); read as a fallback for jet missiles
-- UNVERIFIED: whether the Su-27's R-27ER / R-73 come through MissileVisuals too. Su27System.Remote event names other than
-- BombStart/BombEnd are counted in Missiles.Unknown so the next run tells us.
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
	local su = RS:FindFirstChild("Su27System")
	local remote = su and su:FindFirstChild("Remote")
	if remote then
		conns[#conns + 1] = remote.OnClientEvent:Connect(function(name)
			if type(name) == "string" and name ~= "BombStart" and name ~= "BombEnd" then
				Missiles.Unknown[name] = (Missiles.Unknown[name] or 0) + 1
			end
		end)
	end
end

-- jet missiles as instances, if the game puts them there
local function scanFolder()
	local f = workspace:FindFirstChild("Su27Missiles")
	if not f then return end
	for _, c in ipairs(f:GetChildren()) do
		local p = c:IsA("BasePart") and c or (c:IsA("Model") and (c.PrimaryPart or c:FindFirstChildWhichIsA("BasePart")))
		if p then
			local m = track(c, p.Position, os.clock())
			if m then
				m.kind = "SU27"
				if p.AssemblyLinearVelocity.Magnitude > 1 then m.vel = p.AssemblyLinearVelocity end
				m.look = p.CFrame.LookVector
			end
		end
	end
end

-- the most urgent missile coming at pos (moving at myVel): returns m, timeToClosest, missDistance
-- threat = closing, nose within 35° of us (homing), and closest approach within `horizon` seconds
function Missiles.Threat(pos, myVel, horizon)
	scanFolder()
	local now = os.clock()
	local best, bestT, bestMiss
	for id, m in pairs(Missiles.List) do
		if now - m.seen > 1.5 then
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
				local homing = nose > 0.82 or miss < 40 or (m.flagged and nose > 0.3)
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
	if #conns == 0 then pcall(hook) end
end

function Missiles.Destroy()
	for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
	conns = {}
	Missiles.List = {}
end

return Missiles
