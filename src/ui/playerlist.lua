-- PlayerList: the server's players as a scrollable list with avatar headshots, a search box and an "Auto" row on top.
-- Click a player to pick them, click "Auto" (or the picked player again) to go back to automatic targeting.
-- local pl = tab:PlayerList({ Name = "Target player", Callback = function(plr) end, Tag = function(plr) return "ENEMY", color end })
-- pl:Get() -> Player or nil, pl:Set(plr or nil, silent), pl:Refresh() redraws the tags (team changes, deaths).
-- Not saved with configs: a player is only in this server.
local Players = game:GetService("Players")
local Sfx = __import("core/sfx")
local B = __import("ui/base")
local T = B.T
local tween, new, corner, pad, bind, mkStroke, text = B.tween, B.new, B.corner, B.pad, B.bind, B.mkStroke, B.text
local lp = Players.LocalPlayer

local ROW_H, LIST_H = 40, 236

local function headshot(userId)
	return ("rbxthumb://type=AvatarHeadShot&id=%d&w=48&h=48"):format(userId)
end

return function(M)
	function M:PlayerList(o)
		local win = self.win
		local f = B.row(self, o.Name, 0)
		f.AutomaticSize = Enum.AutomaticSize.Y
		local compact = self.inModule == true
		local holder = new("Frame", { Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1, Parent = f },
			{ pad(compact and 6 or 12, compact and 6 or 12, compact and 6 or 10, compact and 8 or 12) })
		new("UIListLayout", { Padding = UDim.new(0, 8), SortOrder = Enum.SortOrder.LayoutOrder, Parent = holder })

		-- head: name + what is picked, then the search box
		local head = new("Frame", { Size = UDim2.new(1, 0, 0, 20), BackgroundTransparency = 1, LayoutOrder = 1, Parent = holder })
		local title = text(win, o.Name, 13, compact and "sub" or "text", T.semi); title.Size = UDim2.new(.5, 0, 1, 0); title.TextWrapped = false; title.Parent = head
		local picked = text(win, "Auto", 12, "accent", T.semi, Enum.TextXAlignment.Right); picked.Position = UDim2.fromScale(.5, 0); picked.Size = UDim2.new(.5, 0, 1, 0); picked.TextWrapped = false; picked.TextTruncate = Enum.TextTruncate.AtEnd; picked.Parent = head

		local sbg = new("Frame", { Size = UDim2.new(1, 0, 0, 28), BorderSizePixel = 0, LayoutOrder = 2, Parent = holder }, { corner(7) })
		bind(win, sbg, "BackgroundColor3", compact and "hover" or "elem")
		local sst = mkStroke(win, "stroke", 0); sst.Parent = sbg
		local search = new("TextBox", { BackgroundTransparency = 1, Size = UDim2.new(1, -20, 1, 0), Position = UDim2.fromOffset(10, 0), Text = "", PlaceholderText = "search name / @username",
			Font = T.font, TextSize = 12, TextXAlignment = Enum.TextXAlignment.Left, ClearTextOnFocus = false, ClipsDescendants = true, Parent = sbg })
		bind(win, search, "TextColor3", "text"); bind(win, search, "PlaceholderColor3", "dim")
		search.Focused:Connect(function() tween(sst, .12, { Color = T.accent }) end)
		search.FocusLost:Connect(function() tween(sst, .15, { Color = T.stroke }) end)

		local list = new("ScrollingFrame", { Size = UDim2.new(1, 0, 0, LIST_H), BackgroundTransparency = 1, BorderSizePixel = 0, LayoutOrder = 3,
			ScrollBarThickness = 3, ScrollingDirection = Enum.ScrollingDirection.Y, CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y, Parent = holder })
		bind(win, list, "ScrollBarImageColor3", "off")
		new("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder, Parent = list })
		pad(0, 6, 0, 0).Parent = list

		local selected -- Player or nil (= Auto)
		local rows = {} -- [Player or "auto"] = { frame, stroke, tag, name, sub }
		local obj = { frame = f }

		local function isSel(key) return (key == "auto" and selected == nil) or key == selected end

		local function paintRow(key)
			local r = rows[key]
			if not r then return end
			local on = isSel(key)
			r.stroke.Color = on and T.accent or T.stroke
			r.stroke.Transparency = on and 0 or 1
			r.name.TextColor3 = on and T.text or T.sub
		end

		local function paintTag(plr)
			local r = rows[plr]
			if not (r and r.tag) then return end
			local label, color = "", T.dim
			if o.Tag then
				local ok, a, b = pcall(o.Tag, plr)
				if ok then label, color = a or "", b or T.dim end
			end
			r.tag.Text = label
			r.tag.TextColor3 = color
			r.tag.Visible = label ~= ""
		end

		local function choose(plr, silent)
			if plr ~= nil and not (typeof(plr) == "Instance" and plr.Parent) then plr = nil end
			local prev = selected
			selected = plr
			picked.Text = plr and plr.DisplayName or "Auto"
			paintRow("auto"); paintRow(prev or "auto"); paintRow(plr or "auto")
			if not silent then
				Sfx.Play("click", .5)
				if o.Callback then task.spawn(o.Callback, plr) end
			end
		end

		local function makeRow(key, order)
			local isAuto = key == "auto"
			local r = {}
			local b = new("TextButton", { Size = UDim2.new(1, 0, 0, ROW_H), BorderSizePixel = 0, AutoButtonColor = false, Text = "", LayoutOrder = order, Parent = list }, { corner(8) })
			bind(win, b, "BackgroundColor3", compact and "hover" or "elem")
			r.stroke = new("UIStroke", { Thickness = 1, Transparency = 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border, Parent = b })
			local av = new("ImageLabel", { Position = UDim2.fromOffset(6, 6), Size = UDim2.fromOffset(28, 28), BorderSizePixel = 0, Parent = b }, { corner(14) })
			bind(win, av, "BackgroundColor3", "off")
			if isAuto then
				av.Image = ""
				local a = text(win, "A", 13, "accent", T.bold, Enum.TextXAlignment.Center); a.Size = UDim2.fromScale(1, 1); a.Parent = av
			else
				av.Image = headshot(key.UserId)
			end
			r.name = text(win, isAuto and "Auto (nearest enemy)" or key.DisplayName, 13, "sub", T.semi)
			r.name.Position = UDim2.fromOffset(42, isAuto and 0 or 4); r.name.Size = UDim2.new(1, -120, 0, isAuto and ROW_H or 18)
			r.name.TextWrapped = false; r.name.TextTruncate = Enum.TextTruncate.AtEnd; r.name.Parent = b
			if not isAuto then
				r.sub = text(win, "@" .. key.Name, 11, "dim"); r.sub.Position = UDim2.fromOffset(42, 21); r.sub.Size = UDim2.new(1, -120, 0, 14)
				r.sub.TextWrapped = false; r.sub.TextTruncate = Enum.TextTruncate.AtEnd; r.sub.Parent = b
				r.tag = text(win, "", 10, "dim", T.bold, Enum.TextXAlignment.Right); r.tag.AnchorPoint = Vector2.new(1, .5)
				r.tag.Position = UDim2.new(1, -10, .5, 0); r.tag.Size = UDim2.fromOffset(72, 16); r.tag.TextWrapped = false; r.tag.Parent = b
			end
			b.MouseEnter:Connect(function() tween(b, .12, { BackgroundColor3 = compact and T.elem or T.hover }) end)
			b.MouseLeave:Connect(function() tween(b, .15, { BackgroundColor3 = compact and T.hover or T.elem }) end)
			b.MouseButton1Click:Connect(function()
				if isAuto or selected == key then choose(nil) else choose(key) end
			end)
			r.frame = b
			rows[key] = r
			paintRow(key)
			if not isAuto then paintTag(key) end
			return r
		end

		local function matches(plr, q)
			if q == "" then return true end
			return plr.Name:lower():find(q, 1, true) ~= nil or plr.DisplayName:lower():find(q, 1, true) ~= nil
		end

		-- order: enemies, then the dead, then your team (other tags after), then by name; the search box filters
		local RANK = o.Rank or { ENEMY = 1, DEAD = 2, TEAM = 3 }
		local function rank(p)
			local r = rows[p]
			return r and r.tag and RANK[r.tag.Text] or 9
		end
		local function layout()
			local q = search.Text:lower():gsub("^@", "")
			local ps = {}
			for _, p in ipairs(Players:GetPlayers()) do if p ~= lp then ps[#ps + 1] = p end end
			table.sort(ps, function(a, b2)
				local ta, tb = rank(a), rank(b2)
				if ta ~= tb then return ta < tb end
				return a.DisplayName:lower() < b2.DisplayName:lower()
			end)
			for i, p in ipairs(ps) do
				local r = rows[p] or makeRow(p, i + 1)
				r.frame.LayoutOrder = i + 1
				r.frame.Visible = matches(p, q)
			end
		end

		local function drop(p)
			local r = rows[p]
			if r then r.frame:Destroy(); rows[p] = nil end
			if selected == p then choose(nil) end -- they left: back to Auto
		end

		makeRow("auto", 0)
		for _, p in ipairs(Players:GetPlayers()) do if p ~= lp then makeRow(p, 1) end end
		layout()
		search:GetPropertyChangedSignal("Text"):Connect(layout)
		table.insert(win.conns, Players.PlayerAdded:Connect(function(p) makeRow(p, 1); layout() end))
		table.insert(win.conns, Players.PlayerRemoving:Connect(drop))

		function obj:Get() return selected end
		function obj:Set(plr, silent) choose(plr, silent) end
		function obj:Refresh()
			for k in pairs(rows) do if k ~= "auto" then paintTag(k) end end
			layout()
		end
		-- the theme switch recolours the rows (the stroke state is ours, not a binding)
		table.insert(win.binds, { f, "Name", function() for k in pairs(rows) do paintRow(k) end; return f.Name end })
		return obj
	end
end
