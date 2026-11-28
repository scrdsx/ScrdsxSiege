-- Visuals tab: player ESP (enemy = the other Roblox Team: Operators vs Defenders).
local ESP = __import("visuals/esp")

return function(ctx)
	local win, safe = ctx.win, ctx.safe
	local t = win:Tab("Visuals", { Section = "Combat", Icon = 3 })

	local mEsp = t:Module({ Name = "Player ESP", Default = false, Callback = function(on) ESP.SetEnabled(on) end })
	mEsp:Section("Shapes")
	mEsp:Toggle({ Name = "Box", Default = ESP.Boxes, Callback = function(v) ESP.Boxes = v end })
	mEsp:Toggle({ Name = "Bracket box style (off = full box)", Default = ESP.Bracket, Callback = function(v) ESP.Bracket = v end })
	mEsp:Toggle({ Name = "Box fill (soft tint)", Default = ESP.Fill, Callback = function(v) ESP.Fill = v end })
	mEsp:Toggle({ Name = "Dark outlines", Default = ESP.Outline, Callback = function(v) ESP.Outline = v end })
	mEsp:Toggle({ Name = "Skeleton", Default = ESP.Skeleton, Callback = function(v) ESP.Skeleton = v end })
	mEsp:Toggle({ Name = "Tracers", Default = ESP.Tracers, Callback = function(v) ESP.Tracers = v end })
	mEsp:Choice({ Name = "Tracer starts at", Options = { "Bottom", "Centre", "Top" }, Default = ESP.TracerFrom, Callback = function(v) ESP.TracerFrom = v end })
	mEsp:Section("Info")
	mEsp:Toggle({ Name = "Name pill", Default = ESP.Names, Callback = function(v) ESP.Names = v end })
	mEsp:Toggle({ Name = "Distance", Default = ESP.Distance, Callback = function(v) ESP.Distance = v end })
	mEsp:Toggle({ Name = "Health bar", Default = ESP.Health, Callback = function(v) ESP.Health = v end })
	mEsp:Toggle({ Name = "Held weapon", Default = ESP.Weapon, Callback = function(v) ESP.Weapon = v end })
	mEsp:Slider({ Name = "Text size", Min = 10, Max = 18, Step = 1, Default = ESP.TextSize, Suffix = " px", Callback = function(v) ESP.SetTextSize(v) end })
	mEsp:Section("Colours")
	mEsp:Toggle({ Name = "Green when you can see them", Default = ESP.VisibleTint, Callback = function(v) ESP.VisibleTint = v end })
	mEsp:ColorPicker({ Name = "Enemy colour", Default = ESP.EnemyColor, Callback = function(c) ESP.EnemyColor = c end })
	mEsp:ColorPicker({ Name = "Visible colour", Default = ESP.VisibleColor, Callback = function(c) ESP.VisibleColor = c end })
	mEsp:ColorPicker({ Name = "Teammate colour", Default = ESP.TeamColor, Callback = function(c) ESP.TeamColor = c end })
	mEsp:Section("Who / range")
	mEsp:Toggle({ Name = "Show teammates", Default = ESP.ShowTeam, Callback = function(v) ESP.ShowTeam = v end })
	mEsp:Slider({ Name = "Max distance", Min = 100, Max = 4000, Step = 50, Default = ESP.MaxDist, Suffix = " st", Callback = function(v) ESP.MaxDist = v end })
	mEsp:Toggle({ Name = "Fade with distance", Default = ESP.Fade, Callback = function(v) ESP.Fade = v end })
	safe("esp", ESP.Start)

end
