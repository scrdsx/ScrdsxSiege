-- Drone tab: autopilot that flies your drone into an enemy player.
local UIS = game:GetService("UserInputService")
local Pilot = __import("drone/autopilot")

return function(ctx)
	local win, safe = ctx.win, ctx.safe
	local t = win:Tab("Drone", { Section = "Combat", Icon = 4 })

	local m = t:Module({ Name = "Drone autopilot", Default = false, Callback = function(on)
		Pilot.Enabled = on
		if on then win:Notify("Autopilot on: launch a drone, it locks the enemy closest to where you fly and steers into them", 4, "success") end
	end })
	m:Label({ Name = "What it does", Value = "flies your drone into an enemy player (Direct sets its speed too)" })
	m:Toggle({ Name = "Lock targets by itself", Default = Pilot.AutoAcquire, Callback = function(v) Pilot.AutoAcquire = v end })
	local relockKey = m:Keybind({ Name = "Lock nearest / switch target", Default = Enum.KeyCode.T })
	local releaseKey = m:Keybind({ Name = "Release target", Default = Enum.KeyCode.G })
	m:Choice({ Name = "Hit", Options = Pilot.AimParts, Default = Pilot.AimAt, Callback = function(v) Pilot.AimAt = v end })
	m:Toggle({ Name = "Lead moving targets", Default = Pilot.Lead, Callback = function(v) Pilot.Lead = v end })
	m:Slider({ Name = "Lock cone", Min = 10, Max = 180, Step = 5, Default = Pilot.Cone, Suffix = "°", Callback = function(v) Pilot.Cone = v end })
	m:Slider({ Name = "Max range", Min = 200, Max = 8000, Step = 100, Default = Pilot.Range, Suffix = " st", Callback = function(v) Pilot.Range = v end })
	m:Toggle({ Name = "Highlight the target", Default = Pilot.Highlight, Callback = function(v) Pilot.Highlight = v end })

	t:Section("Target player")
	local picker = t:PlayerList({ Name = "Go for this player only", Tag = Pilot.TagFor, Callback = function(plr)
		Pilot.Forced = plr
		win:Notify(plr and ("Drone autopilot: only " .. plr.DisplayName .. " (@" .. plr.Name .. ")") or "Drone autopilot: back to auto targets", 3)
	end })

	t:Section("Steering")
	t:Choice({ Name = "Method (Direct flies the drone itself)", Options = Pilot.Methods, Default = Pilot.Method, Callback = function(v) Pilot.Method = v end })
	t:Slider({ Name = "Direct turn rate", Min = 30, Max = 1080, Step = 10, Default = Pilot.TurnRate, Suffix = " °/s", Callback = function(v) Pilot.TurnRate = v end })
	t:Slider({ Name = "Direct speed (of the drone's limit)", Min = 10, Max = 150, Step = 5, Default = Pilot.SpeedPct, Suffix = " %", Callback = function(v) Pilot.SpeedPct = v end })
	t:Slider({ Name = "Mouse gain (lower if it wobbles)", Min = 0.5, Max = 20, Step = 0.5, Default = Pilot.Gain, Suffix = " px/°", Callback = function(v) Pilot.Gain = v end })
	t:Slider({ Name = "Max mouse step", Min = 10, Max = 300, Step = 10, Default = Pilot.MaxStep, Suffix = " px", Callback = function(v) Pilot.MaxStep = v end })
	t:Toggle({ Name = "Invert pitch (Mouse, if it dives when it should climb)", Default = Pilot.InvertPitch, Callback = function(v) Pilot.InvertPitch = v end })
	local lInfo = t:Label({ Name = "Status", Value = Pilot.Info })

	t:Section("Missile dodge")
	t:Toggle({ Name = "Dodge missiles (with the autopilot)", Default = Pilot.Dodge, Callback = function(v) Pilot.Dodge = v end })
	t:Toggle({ Name = "Also dodge when the autopilot is off", Default = Pilot.DodgeAlways, Callback = function(v) Pilot.DodgeAlways = v end })
	t:Slider({ Name = "Start beaming (cross its path) at", Min = 1, Max = 8, Step = 0.25, Default = Pilot.DodgeHorizon, Suffix = " s", Callback = function(v) Pilot.DodgeHorizon = v end })
	t:Slider({ Name = "Hard reverse at", Min = 0.2, Max = 2, Step = 0.05, Default = Pilot.BreakTime, Suffix = " s", Callback = function(v) Pilot.BreakTime = v end })
	t:Toggle({ Name = "Dive while dodging (if there is room)", Default = Pilot.DodgeDive, Callback = function(v) Pilot.DodgeDive = v end })
	local lMissiles = t:Label({ Name = "Missiles", Value = Pilot.MissileInfo() })

	Pilot.MenuOpen = function() return win.visible end -- never move the mouse while the menu is open
	safe("autopilot", Pilot.Start)
	table.insert(win.conns, UIS.InputBegan:Connect(function(i)
		if i.UserInputType ~= Enum.UserInputType.Keyboard or UIS:GetFocusedTextBox() then return end
		if relockKey:IsListening() or releaseKey:IsListening() then return end
		if relockKey:Get() == i.KeyCode then Pilot.Relock() end
		if releaseKey:Get() == i.KeyCode then Pilot.Release() end
	end))
	task.spawn(function()
		while ctx.alive() do
			task.wait(0.3)
			pcall(function() lInfo:Set(Pilot.Info) end)
			pcall(function() lMissiles:Set(Pilot.MissileInfo()) end)
		end
	end)
	task.spawn(function()
		while ctx.alive() do
			task.wait(1)
			pcall(function() picker:Refresh() end)
			if Pilot.Forced == nil and picker:Get() ~= nil then pcall(function() picker:Set(nil, true) end) end
		end
	end)
end
