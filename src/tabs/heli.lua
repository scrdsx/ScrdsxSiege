-- Heli tab: three cards that each work on their own (aim, autopilot, flares), the target player list, status + diagnostics.
local UIS = game:GetService("UserInputService")
local Heli = __import("heli/ka52")

return function(ctx)
	local win, safe = ctx.win, ctx.safe
	local t = win:Tab("Heli", { Section = "Combat", Icon = 12 })

	-- AIM ------------------------------------------------------------------------------------------------------------------------
	local m = t:Module({ Name = "Ka-52 aim", Default = false, Callback = function(on)
		Heli.Enabled = on
		if on then
			win:Notify("Ka-52 aim on: gunner view locks the real gun on the target, other views rewrite the aim sent to the server", 4, "success")
			if Heli.HookFailed then win:Notify("no hookmetamethod: use gunner view (right mouse / T), that lock does not need it", 6, "warn") end
		end
	end })
	m:Toggle({ Name = "Lock the real gun on target (gunner view)", Default = Heli.AimLock, Callback = function(v) Heli.AimLock = v end })
	m:Toggle({ Name = "Lock targets by itself", Default = Heli.AutoAcquire, Callback = function(v) Heli.AutoAcquire = v end })
	m:Choice({ Name = "Targets", Options = Heli.TargetModes, Default = Heli.Targets, Callback = function(v) Heli.Targets = v end })
	m:Choice({ Name = "Hit (players)", Options = Heli.AimParts, Default = Heli.AimAt, Callback = function(v) Heli.AimAt = v end })
	local relockKey = m:Keybind({ Name = "Lock nearest / switch target", Default = Enum.KeyCode.Z })
	local releaseKey = m:Keybind({ Name = "Release target", Default = Enum.KeyCode.C }) -- X is the game's own key in the Ka-52
	local iglaKey = m:Keybind({ Name = "Igla now (no lock wait)", Default = Enum.KeyCode.B })
	m:Toggle({ Name = "Lead moving targets", Default = Heli.Lead, Callback = function(v) Heli.Lead = v end })
	m:Slider({ Name = "Lock cone (from your camera)", Min = 5, Max = 180, Step = 5, Default = Heli.Fov, Suffix = "°", Callback = function(v) Heli.Fov = v end })
	m:Slider({ Name = "Max range", Min = 300, Max = 8000, Step = 100, Default = Heli.Range, Suffix = " st", Callback = function(v) Heli.Range = v end })
	m:Section("Auto fire")
	m:Toggle({ Name = "Cannon fires by itself", Default = Heli.AutoGun, Callback = function(v) Heli.AutoGun = v end })
	m:Slider({ Name = "Cannon range", Min = 300, Max = 4500, Step = 100, Default = Heli.GunRange, Suffix = " st", Callback = function(v) Heli.GunRange = v end })
	m:Toggle({ Name = "Igla at aircraft by itself", Default = Heli.AutoIgla, Callback = function(v) Heli.AutoIgla = v end })
	m:Toggle({ Name = "Vikhr at players by itself", Default = Heli.AutoAtgm, Callback = function(v) Heli.AutoAtgm = v end })
	m:Toggle({ Name = "Igla always goes to my target", Default = Heli.IglaOverride, Callback = function(v) Heli.IglaOverride = v end })
	m:Toggle({ Name = "Highlight the target", Default = Heli.Highlight, Callback = function(v) Heli.Highlight = v end })

	-- AUTOPILOT ------------------------------------------------------------------------------------------------------------------
	local ap = t:Module({ Name = "Ka-52 autopilot", Default = false, Callback = function(on)
		Heli.Autopilot = on
		if on then win:Notify("Autopilot on: it takes off, flies to your target, parks at the set distance and shoots", 4, "success") end
	end })
	local apKey = ap:Keybind({ Name = "Autopilot on / off", Default = Enum.KeyCode.P })
	ap:Toggle({ Name = "Gunner view while flying (real gun lock)", Default = Heli.APGunner, Callback = function(v) Heli.APGunner = v end })
	ap:Toggle({ Name = "Shoot while flying", Default = Heli.APFire, Callback = function(v) Heli.APFire = v end })
	ap:Slider({ Name = "Park this far from the target", Min = 150, Max = 3000, Step = 50, Default = Heli.Standoff, Suffix = " st", Callback = function(v) Heli.Standoff = v end })
	ap:Slider({ Name = "Cruise height above ground", Min = 15, Max = 300, Step = 5, Default = Heli.CruiseAgl, Suffix = " m", Callback = function(v) Heli.CruiseAgl = v end })
	ap:Slider({ Name = "Max speed", Min = 60, Max = 300, Step = 10, Default = Heli.MaxKmh, Suffix = " km/h", Callback = function(v) Heli.MaxKmh = v end })
	ap:Slider({ Name = "Max climb rate", Min = 3, Max = 25, Step = 1, Default = Heli.Climb, Suffix = " m/s", Callback = function(v) Heli.Climb = v end })
	ap:Slider({ Name = "Max sink rate", Min = 2, Max = 15, Step = 1, Default = Heli.Sink, Suffix = " m/s", Callback = function(v) Heli.Sink = v end })

	-- FLARES ---------------------------------------------------------------------------------------------------------------------
	local fl = t:Module({ Name = "Auto flares", Default = false, Callback = function(on) Heli.AutoFlares = on end })
	fl:Slider({ Name = "Flare when it hits in", Min = 0.5, Max = 6, Step = 0.25, Default = Heli.FlareLead, Suffix = " s", Callback = function(v) Heli.FlareLead = v end })
	fl:Slider({ Name = "Flares per missile", Min = 1, Max = 8, Step = 1, Default = Heli.FlaresPerMissile, Callback = function(v) Heli.FlaresPerMissile = v end })
	fl:Slider({ Name = "Gap between flares", Min = 0.1, Max = 1.5, Step = 0.05, Default = Heli.FlareGap, Suffix = " s", Callback = function(v) Heli.FlareGap = v end })

	t:Section("Target player")
	local picker = t:PlayerList({ Name = "Go for this player only", Tag = Heli.TagFor, Callback = function(plr)
		Heli.Forced = plr
		win:Notify(plr and ("Ka-52: only " .. plr.DisplayName .. " (@" .. plr.Name .. "), on foot or in whatever they fly") or "Ka-52: back to auto targets", 3)
	end })

	t:Section("Status")
	local lLink = t:Label({ Name = "Control", Value = Heli.LinkInfo() })
	local lInfo = t:Label({ Name = "Status", Value = Heli.Info })
	local lMis = t:Label({ Name = "Missiles", Value = Heli.MissileInfo() })
	t:Button({ Name = "Copy Ka-52 diagnostics", Callback = function()
		local txt = Heli.Diag()
		local ok = pcall(function() setclipboard(txt) end)
		win:Notify(ok and "Ka-52 diagnostics copied, paste them to me" or "no setclipboard: printed to the F9 console", 4)
		if not ok then print(txt) end
	end })
	Heli.MenuOpen = function() return win.visible end -- never move the mouse while the menu is open

	safe("ka52", Heli.Start)
	table.insert(win.conns, UIS.InputBegan:Connect(function(i)
		if i.UserInputType ~= Enum.UserInputType.Keyboard or UIS:GetFocusedTextBox() then return end
		if relockKey:IsListening() or releaseKey:IsListening() or iglaKey:IsListening() or apKey:IsListening() then return end
		if apKey:Get() == i.KeyCode then ap:Set(not Heli.Autopilot) end
		if relockKey:Get() == i.KeyCode then Heli.Relock() end
		if releaseKey:Get() == i.KeyCode then Heli.Release() end
		if iglaKey:Get() == i.KeyCode then win:Notify(Heli.IglaNow(), 2) end
	end))
	task.spawn(function()
		while ctx.alive() do
			task.wait(0.3)
			pcall(function() lInfo:Set(Heli.Info) end)
			pcall(function() lLink:Set(Heli.LinkInfo()) end)
			pcall(function() lMis:Set(Heli.MissileInfo()) end)
		end
	end)
	task.spawn(function()
		while ctx.alive() do
			task.wait(1)
			pcall(function() picker:Refresh() end)
			if Heli.Forced == nil and picker:Get() ~= nil then pcall(function() picker:Set(nil, true) end) end
		end
	end)
end
