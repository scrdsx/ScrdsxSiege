-- Heli tab: Ka-52 aim (cannon + Vikhr silent aim, Igla on any aircraft).
local UIS = game:GetService("UserInputService")
local Heli = __import("heli/ka52")

return function(ctx)
	local win, safe = ctx.win, ctx.safe
	local t = win:Tab("Heli", { Section = "Combat", Icon = 12 })

	local m = t:Module({ Name = "Ka-52 aim", Default = false, Callback = function(on)
		Heli.Enabled = on
		if on then
			win:Notify("Ka-52 aim on: cannon and Vikhr hit the locked target, Igla goes to locked aircraft", 4, "success")
			if Heli.HookFailed then win:Notify("your executor has no hookmetamethod: only the highlight works", 6, "warn") end
		end
	end })
	m:Label({ Name = "What it does", Value = "aims the 2A42 / Vikhr at your target; you fire, camera stays yours" })
	m:Toggle({ Name = "Lock targets by itself", Default = Heli.AutoAcquire, Callback = function(v) Heli.AutoAcquire = v end })
	m:Choice({ Name = "Targets", Options = Heli.TargetModes, Default = Heli.Targets, Callback = function(v) Heli.Targets = v end })
	m:Choice({ Name = "Hit (players)", Options = Heli.AimParts, Default = Heli.AimAt, Callback = function(v) Heli.AimAt = v end })
	local relockKey = m:Keybind({ Name = "Lock nearest / switch target", Default = Enum.KeyCode.Z })
	local releaseKey = m:Keybind({ Name = "Release target", Default = Enum.KeyCode.X })
	local iglaKey = m:Keybind({ Name = "Igla now (no lock wait)", Default = Enum.KeyCode.B })
	m:Toggle({ Name = "Lead moving targets", Default = Heli.Lead, Callback = function(v) Heli.Lead = v end })
	m:Slider({ Name = "Lock cone (from your camera)", Min = 5, Max = 180, Step = 5, Default = Heli.Fov, Suffix = "°", Callback = function(v) Heli.Fov = v end })
	m:Slider({ Name = "Max range", Min = 300, Max = 8000, Step = 100, Default = Heli.Range, Suffix = " st", Callback = function(v) Heli.Range = v end })
	m:Toggle({ Name = "Igla always goes to my target", Default = Heli.IglaOverride, Callback = function(v) Heli.IglaOverride = v end })
	m:Toggle({ Name = "Highlight the target", Default = Heli.Highlight, Callback = function(v) Heli.Highlight = v end })
	local lInfo = t:Label({ Name = "Status", Value = Heli.Info })

	safe("ka52", Heli.Start)
	table.insert(win.conns, UIS.InputBegan:Connect(function(i)
		if i.UserInputType ~= Enum.UserInputType.Keyboard or UIS:GetFocusedTextBox() then return end
		if relockKey:IsListening() or releaseKey:IsListening() or iglaKey:IsListening() then return end
		if relockKey:Get() == i.KeyCode then Heli.Relock() end
		if releaseKey:Get() == i.KeyCode then Heli.Release() end
		if iglaKey:Get() == i.KeyCode and Heli.Enabled then win:Notify(Heli.IglaNow(), 2) end
	end))
	task.spawn(function()
		while ctx.alive() do
			task.wait(0.3)
			pcall(function() lInfo:Set(Heli.Info) end)
		end
	end)
end
