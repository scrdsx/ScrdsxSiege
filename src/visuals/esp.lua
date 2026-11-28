-- ESP for shooters (same light design as ScrdsxScript's ESP v3): box (full or bracket), health bar, name pill (dot, name, distance),
-- held weapon, skeleton, tracers, "visible" tint (line of sight), enemy / team colours, distance fade.
-- Cheap: a player's GUI is only made when first drawn, every property is written only when it changes, no per-frame tables.
-- Teams: Roblox Teams when the game uses them (same team = teammate); without teams everyone is an enemy.
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TextService = game:GetService("TextService")
local lp = Players.LocalPlayer
local V3 = Vector3.new

local ESP = {
	Enabled = false, Boxes = true, Bracket = true, Fill = true, Outline = true, Health = true, Names = true, Distance = true, Weapon = true,
	Skeleton = false, Tracers = false, TracerFrom = "Bottom", VisibleTint = true, ShowTeam = false, Fade = true, MaxDist = 1500, TextSize = 13,
	EnemyColor = Color3.fromRGB(255, 108, 92), TeamColor = Color3.fromRGB(122, 172, 255), VisibleColor = Color3.fromRGB(150, 230, 140),
	Info = "off",
}

local BLACK = Color3.new(0, 0, 0)
local TEXT, SUB = Color3.fromRGB(245, 239, 229), Color3.fromRGB(165, 155, 143)
local PILL_BG = Color3.fromRGB(20, 17, 15)
local HP_LO, HP_MID, HP_HI = Color3.fromRGB(236, 96, 80), Color3.fromRGB(236, 196, 110), Color3.fromRGB(150, 214, 140)
local BONES_R15 = {
	{ "Head", "UpperTorso" }, { "UpperTorso", "LowerTorso" },
	{ "UpperTorso", "LeftUpperArm" }, { "LeftUpperArm", "LeftLowerArm" }, { "LeftLowerArm", "LeftHand" },
	{ "UpperTorso", "RightUpperArm" }, { "RightUpperArm", "RightLowerArm" }, { "RightLowerArm", "RightHand" },
	{ "LowerTorso", "LeftUpperLeg" }, { "LeftUpperLeg", "LeftLowerLeg" }, { "LeftLowerLeg", "LeftFoot" },
	{ "LowerTorso", "RightUpperLeg" }, { "RightUpperLeg", "RightLowerLeg" }, { "RightLowerLeg", "RightFoot" },
}
local BONES_R6 = { { "Head", "Torso" }, { "Torso", "Left Arm" }, { "Torso", "Right Arm" }, { "Torso", "Left Leg" }, { "Torso", "Right Leg" } }
local BRACKET = NumberSequence.new({
	NumberSequenceKeypoint.new(0, 0), NumberSequenceKeypoint.new(.22, 0), NumberSequenceKeypoint.new(.24, 1),
	NumberSequenceKeypoint.new(.76, 1), NumberSequenceKeypoint.new(.78, 0), NumberSequenceKeypoint.new(1, 0),
})

local function guiParent()
	local ok, h = pcall(function() return gethui and gethui() end)
	if ok and h then return h end
	ok, h = pcall(function() return game:GetService("CoreGui") end)
	if ok and h then return h end
	return lp:WaitForChild("PlayerGui")
end
local function mk(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	if parent then o.Parent = parent end
	return o
end

-- is this player on the other side?
function ESP.IsEnemy(plr)
	if plr == lp then return false end
	local a, b = lp.Team, plr.Team
	if a and b and a == b and not lp.Neutral then return false end
	return true
end

local widthCache = {}
local function textW(s, size, font)
	local k = s .. "\0" .. size
	local w = widthCache[k]
	if not w then
		w = 0
		pcall(function() w = TextService:GetTextSize(s, size, font, Vector2.new(1000, 100)).X end)
		widthCache[k] = w
	end
	return w
end

local gui, conn, addConn, remConn
local entries = {}
local rayParams = RaycastParams.new()
rayParams.FilterType = Enum.RaycastFilterType.Exclude
rayParams.IgnoreWater = true

local function hpColor(f)
	if f > 0.5 then return HP_MID:Lerp(HP_HI, (f - 0.5) * 2) end
	return HP_LO:Lerp(HP_MID, f * 2)
end
local function vis(f, v) if f.Visible ~= v then f.Visible = v end end
local function rect(e, f, x, y, w, h)
	local c = e.r[f]
	if not c then c = { 0, 0, 0, 0, false }; e.r[f] = c end
	if not c[5] or math.abs(c[1] - x) > .5 or math.abs(c[2] - y) > .5 or math.abs(c[3] - w) > .5 or math.abs(c[4] - h) > .5 then
		c[1], c[2], c[3], c[4], c[5] = x, y, w, h, true
		f.Position = UDim2.fromOffset(x, y); f.Size = UDim2.fromOffset(w, h)
	end
end
local function prop(e, key, f, p, v) if e.p[key] ~= v then e.p[key] = v; f[p] = v end end
local function seg(e, f, x1, y1, x2, y2, th)
	local c = e.r[f]
	if not c then c = { 0, 0, 0, 0, 0, false }; e.r[f] = c end
	if not c[6] or math.abs(c[1] - x1) > .5 or math.abs(c[2] - y1) > .5 or math.abs(c[3] - x2) > .5 or math.abs(c[4] - y2) > .5 or c[5] ~= th then
		c[1], c[2], c[3], c[4], c[5], c[6] = x1, y1, x2, y2, th, true
		local dx, dy = x2 - x1, y2 - y1
		f.Size = UDim2.fromOffset(math.sqrt(dx * dx + dy * dy), th)
		f.Position = UDim2.fromOffset(x1 + dx / 2, y1 + dy / 2)
		f.Rotation = math.deg(math.atan2(dy, dx))
	end
end
local function line(z) return mk("Frame", { AnchorPoint = Vector2.new(.5, .5), BorderSizePixel = 0, BackgroundColor3 = TEXT, Visible = false, ZIndex = z or 2 }, gui) end

local function build(e)
	e.boxO = mk("Frame", { BackgroundTransparency = 1, BorderSizePixel = 0, Visible = false, ZIndex = 1 }, gui)
	mk("UICorner", { CornerRadius = UDim.new(0, 3) }, e.boxO)
	e.boxOS = mk("UIStroke", { Thickness = 3, Color = BLACK, Transparency = 0.55 }, e.boxO)
	e.boxOG = mk("UIGradient", { Transparency = BRACKET, Enabled = false }, e.boxOS)
	e.box = mk("Frame", { BackgroundColor3 = TEXT, BackgroundTransparency = 1, BorderSizePixel = 0, Visible = false, ZIndex = 2 }, gui)
	mk("UICorner", { CornerRadius = UDim.new(0, 3) }, e.box)
	e.boxS = mk("UIStroke", { Thickness = 1.2, Color = TEXT }, e.box)
	e.boxG = mk("UIGradient", { Transparency = BRACKET, Enabled = false }, e.boxS)
	e.hpBg = mk("Frame", { BackgroundColor3 = BLACK, BackgroundTransparency = 0.35, BorderSizePixel = 0, Visible = false, ZIndex = 2 }, gui)
	mk("UICorner", { CornerRadius = UDim.new(1, 0) }, e.hpBg)
	e.hp = mk("Frame", { AnchorPoint = Vector2.new(0, 1), Position = UDim2.new(0, 1, 1, -1), Size = UDim2.new(1, -2, 1, -2), BorderSizePixel = 0, BackgroundColor3 = HP_HI, ZIndex = 3 }, e.hpBg)
	mk("UICorner", { CornerRadius = UDim.new(1, 0) }, e.hp)
	e.pill = mk("Frame", { AnchorPoint = Vector2.new(.5, 1), BackgroundColor3 = PILL_BG, BackgroundTransparency = 0.18, BorderSizePixel = 0, Visible = false, ZIndex = 4 }, gui)
	mk("UICorner", { CornerRadius = UDim.new(1, 0) }, e.pill)
	e.pillS = mk("UIStroke", { Thickness = 1, Color = TEXT, Transparency = 0.8 }, e.pill)
	e.dot = mk("Frame", { AnchorPoint = Vector2.new(0, .5), Position = UDim2.new(0, 8, .5, 0), Size = UDim2.fromOffset(6, 6), BorderSizePixel = 0, BackgroundColor3 = TEXT, ZIndex = 5 }, e.pill)
	mk("UICorner", { CornerRadius = UDim.new(1, 0) }, e.dot)
	e.nameL = mk("TextLabel", { Position = UDim2.fromOffset(19, 0), Size = UDim2.new(1, -19, 1, 0), BackgroundTransparency = 1, Font = Enum.Font.BuilderSansBold,
		TextSize = ESP.TextSize, TextColor3 = TEXT, TextXAlignment = Enum.TextXAlignment.Left, Text = "", ZIndex = 5 }, e.pill)
	e.distL = mk("TextLabel", { AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, -9, 0, 0), Size = UDim2.new(0, 60, 1, 0), BackgroundTransparency = 1, Font = Enum.Font.BuilderSansMedium,
		TextSize = ESP.TextSize - 2, TextColor3 = SUB, TextXAlignment = Enum.TextXAlignment.Right, Text = "", ZIndex = 5 }, e.pill)
	e.wep = mk("TextLabel", { AnchorPoint = Vector2.new(.5, 0), Size = UDim2.fromOffset(220, ESP.TextSize + 2), BackgroundTransparency = 1, Font = Enum.Font.BuilderSansBold,
		TextSize = ESP.TextSize - 2, TextColor3 = Color3.fromRGB(236, 211, 172), TextStrokeColor3 = BLACK, TextStrokeTransparency = 0.45, Text = "", Visible = false, ZIndex = 4 }, gui)
	e.built = true
end
local PARTS = { "boxO", "box", "hpBg", "pill", "wep", "lineO", "line" }

local function hide(e)
	if e.hidden then return end
	e.hidden = true
	if not e.built then return end
	for _, k in ipairs(PARTS) do if e[k] then e[k].Visible = false end end
	if e.bones then for _, b in ipairs(e.bones) do b.Visible = false end end
	for _, c in pairs(e.r) do c[#c] = false end
end
local function newEntry(plr) entries[plr] = { plr = plr, r = {}, p = {}, hidden = true } end
local function dropEntry(plr)
	local e = entries[plr]
	if not e then return end
	entries[plr] = nil
	for _, k in ipairs(PARTS) do if e[k] then pcall(function() e[k]:Destroy() end) end end
	if e.bones then for _, b in ipairs(e.bones) do pcall(function() b:Destroy() end) end end
end

local function charRef(e, plr, now)
	local ch = plr.Character
	if ch ~= e.ch or (e.hrp and e.hrp.Parent ~= ch) or (not e.hrp and now - (e.retry or 0) > 0.5) then
		e.ch, e.retry = ch, now
		e.hrp = ch and (ch:FindFirstChild("HumanoidRootPart") or ch.PrimaryPart)
		e.hum = ch and ch:FindFirstChildOfClass("Humanoid")
		e.head = ch and ch:FindFirstChild("Head")
		e.bl = nil
		e.foot = 3
		if e.hrp and e.hum then
			local r6 = e.hum.RigType == Enum.HumanoidRigType.R6
			e.foot = e.hrp.Size.Y / 2 + (r6 and 2 or math.max(e.hum.HipHeight, 1.2))
		end
	end
	return ch, e.hrp, e.hum
end

-- line of sight from the camera to a part (ignores you and the target's own body)
function ESP.CanSee(part, ch, camPos)
	local myCh = lp.Character
	rayParams.FilterDescendantsInstances = myCh and { myCh, ch } or { ch }
	local d = part.Position - camPos
	return workspace:Raycast(camPos, d, rayParams) == nil
end

local function update()
	if not gui then return end
	local cam = workspace.CurrentCamera
	if not cam then return end
	if not ESP.Enabled then
		if not ESP._idle then for _, e in pairs(entries) do hide(e) end; ESP._idle = true end
		return
	end
	ESP._idle = false
	local myHrp = lp.Character and lp.Character:FindFirstChild("HumanoidRootPart")
	local origin = myHrp and myHrp.Position or cam.CFrame.Position
	local camPos = cam.CFrame.Position
	local vs = cam.ViewportSize
	local now = os.clock()
	local ts = ESP.TextSize
	for plr, e in pairs(entries) do
		local shown = false
		local ch, hrp, hum = charRef(e, plr, now)
		if hrp and hum and hum.Health > 0 then
			local enemy = ESP.IsEnemy(plr)
			local d = (hrp.Position - origin).Magnitude
			if (enemy or ESP.ShowTeam) and d <= ESP.MaxDist then
				local head = e.head
				local topW = (head and head.Parent) and (head.Position + V3(0, head.Size.Y * 0.62, 0)) or (hrp.Position + V3(0, 2.6, 0))
				local top = cam:WorldToViewportPoint(topW)
				local bot = cam:WorldToViewportPoint(hrp.Position - V3(0, e.foot or 3, 0))
				if top.Z > 0 and bot.Z > 0 and bot.Y > -50 and top.Y < vs.Y + 50 then
					shown = true
					if not e.built then build(e) end
					e.hidden = false
					-- slow part (4x a second): line of sight, held weapon
					if now - (e.slow or 0) > 0.25 then
						e.slow = now + math.random() * 0.05
						e.seen = ESP.VisibleTint and enemy and head and ESP.CanSee(head, ch, camPos) or false
						local tool = ESP.Weapon and ch:FindFirstChildOfClass("Tool")
						e.wepText = tool and tool.Name or ""
					end
					local c = (not enemy) and ESP.TeamColor or (e.seen and ESP.VisibleColor or ESP.EnemyColor)
					local h = math.max(bot.Y - top.Y, 6)
					local w = math.max(h * 0.58, 4)
					local cx = (top.X + bot.X) / 2
					local x0, y0 = cx - w / 2, top.Y
					local far = d > ESP.MaxDist * 0.6
					local fade = ESP.Fade and math.clamp(1 - (d - ESP.MaxDist * 0.6) / (ESP.MaxDist * 0.4), 0.2, 1) or 1
					local trQ = math.floor((1 - fade) * 20 + .5) / 20

					vis(e.box, ESP.Boxes); vis(e.boxO, ESP.Boxes and ESP.Outline)
					if ESP.Boxes then
						rect(e, e.box, x0, y0, w, h)
						prop(e, "bc", e.boxS, "Color", c); prop(e, "bt", e.boxS, "Transparency", trQ)
						prop(e, "bk", e.boxG, "Enabled", ESP.Bracket); prop(e, "bok", e.boxOG, "Enabled", ESP.Bracket)
						prop(e, "fc", e.box, "BackgroundColor3", c); prop(e, "ft", e.box, "BackgroundTransparency", ESP.Fill and (0.88 + trQ * 0.12) or 1)
						if ESP.Outline then rect(e, e.boxO, x0, y0, w, h); prop(e, "ot", e.boxOS, "Transparency", 0.55 + trQ * 0.45) end
					end

					local hpOn = ESP.Health and not far
					vis(e.hpBg, hpOn)
					if hpOn then
						local fq = math.floor(math.clamp(hum.Health / math.max(hum.MaxHealth, 1), 0, 1) * 40 + .5) / 40
						rect(e, e.hpBg, x0 - 6, y0, 3, h)
						if e.p.hf ~= fq then e.p.hf = fq; e.hp.Size = UDim2.new(1, -2, fq, -2 * fq); e.hp.BackgroundColor3 = hpColor(fq) end
					end

					local pillOn = ESP.Names or ESP.Distance
					vis(e.pill, pillOn)
					if pillOn then
						local nameT = ESP.Names and plr.DisplayName or ""
						local dq = d < 100 and math.floor(d) or math.floor(d / 5) * 5
						local distT = ESP.Distance and (dq .. " st") or ""
						if e.p.nt ~= nameT or e.p.dt ~= distT or e.p.ts ~= ts then
							e.p.nt, e.p.dt, e.p.ts = nameT, distT, ts
							e.nameL.Text = nameT; e.distL.Text = distT
							e.nameL.TextSize = ts; e.distL.TextSize = ts - 2
							local nw = nameT ~= "" and textW(nameT, ts, Enum.Font.BuilderSansBold) or 0
							local dw = distT ~= "" and (textW(distT, ts - 2, Enum.Font.BuilderSansMedium) + 8) or 0
							e.pw, e.ph = math.floor(19 + nw + dw + 10), ts + 9
							e.distL.Size = UDim2.new(0, dw, 1, 0)
						end
						rect(e, e.pill, cx, y0 - 4, e.pw or 60, e.ph or 22)
						prop(e, "dc", e.dot, "BackgroundColor3", c); prop(e, "sc", e.pillS, "Color", c)
						prop(e, "pt", e.pill, "BackgroundTransparency", 0.18 + trQ * 0.6); prop(e, "ntr", e.nameL, "TextTransparency", trQ)
					end

					local wep = (not far) and e.wepText or ""
					vis(e.wep, wep ~= "")
					if wep ~= "" then rect(e, e.wep, cx, y0 + h + 3, 220, ts + 2); prop(e, "wt", e.wep, "Text", wep); prop(e, "wts", e.wep, "TextSize", ts - 2) end

					if ESP.Skeleton and d < 300 then
						if not e.bones then e.bones = {}; for i = 1, #BONES_R15 do e.bones[i] = line(2) end end
						local rig = hum.RigType == Enum.HumanoidRigType.R15 and BONES_R15 or BONES_R6
						if not e.bl or (e.bmiss and now - (e.btm or 0) > 1) then
							e.btm, e.bmiss, e.bl = now, false, {}
							for i, b in ipairs(rig) do
								local q1, q2 = ch:FindFirstChild(b[1]), ch:FindFirstChild(b[2])
								e.bl[i] = { q1, q2 }
								if not (q1 and q2) then e.bmiss = true end
							end
						end
						for i, bf in ipairs(e.bones) do
							local pair, used = e.bl[i], false
							if pair and pair[1] and pair[2] then
								local a, z = cam:WorldToViewportPoint(pair[1].Position), cam:WorldToViewportPoint(pair[2].Position)
								if a.Z > 0 and z.Z > 0 then seg(e, bf, a.X, a.Y, z.X, z.Y, 1.4); used = true end
							end
							vis(bf, used)
						end
						if e.p.skc ~= c or e.p.skt ~= trQ then
							e.p.skc, e.p.skt = c, trQ
							for _, bf in ipairs(e.bones) do bf.BackgroundColor3 = c; bf.BackgroundTransparency = trQ end
						end
					elseif e.bones then
						for _, bf in ipairs(e.bones) do vis(bf, false) end
					end

					if ESP.Tracers then
						if not e.line then e.lineO = line(1); e.lineO.BackgroundColor3 = BLACK; e.lineO.BackgroundTransparency = 0.6; e.line = line(2) end
						vis(e.line, true); vis(e.lineO, ESP.Outline)
						local ox, oy = vs.X / 2, vs.Y - 2
						if ESP.TracerFrom == "Centre" then oy = vs.Y / 2 elseif ESP.TracerFrom == "Top" then oy = 2 end
						seg(e, e.line, ox, oy, cx, y0 + h, 1.4)
						if ESP.Outline then seg(e, e.lineO, ox, oy, cx, y0 + h, 3.4) end
						prop(e, "lc", e.line, "BackgroundColor3", c); prop(e, "lt", e.line, "BackgroundTransparency", 0.15 + trQ * 0.85)
					elseif e.line then
						vis(e.line, false); vis(e.lineO, false)
					end
				end
			end
		end
		if not shown then hide(e) end
	end
end

function ESP.SetEnabled(v)
	ESP.Enabled = v
	ESP.Info = v and "on" or "off"
end
function ESP.SetTextSize(n) ESP.TextSize = n end

function ESP.Start()
	if gui then return end
	gui = mk("ScreenGui", { Name = tostring(math.random(1e6, 9e6)), ResetOnSpawn = false, IgnoreGuiInset = true, DisplayOrder = 4, ZIndexBehavior = Enum.ZIndexBehavior.Sibling }, guiParent())
	for _, p in ipairs(Players:GetPlayers()) do if p ~= lp then newEntry(p) end end
	addConn = Players.PlayerAdded:Connect(function(p) if p ~= lp then newEntry(p) end end)
	remConn = Players.PlayerRemoving:Connect(dropEntry)
	conn = RunService.RenderStepped:Connect(function()
		local ok, err = pcall(update)
		if not ok and ESP.Info ~= "error" then ESP.Info = "error"; warn("[esp] " .. tostring(err)) end
	end)
end

function ESP.Destroy()
	for _, c in ipairs({ conn, addConn, remConn }) do if c then pcall(function() c:Disconnect() end) end end
	conn, addConn, remConn = nil, nil, nil
	if gui then pcall(function() gui:Destroy() end) end
	gui, entries = nil, {}
end

return ESP
