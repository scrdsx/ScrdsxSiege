# Scrdsx Siege

Script for Drone Siege (Roblox, War Interactive), on the same Mocha GUI as ScrdsxScript / Scrdsx Reload.

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/scrdsx/ScrdsxSiege/main/loader.lua?t=" .. os.time()))()
```

- **Drone:** autopilot for Operators: locks an enemy player and steers your drone into them (Direct: flies the client-simulated drone body at its own speed limit; or Mouse: moves the mouse; lead on moving targets, lock / release keys) and a missile dodge that reads the missiles the server streams (MissileVisuals) and breaks across their path
- **Heli:** Ka-52 aim: cannon + Vikhr silent aim at a locked player or aircraft (lead, inside the gun cone), Igla always at your target, "Igla now" key, auto fire (cannon / Igla / Vikhr) and an autopilot that hunts the nearest enemy (mouse-aim flight + W/S height hold)
- **Visuals:** player ESP (enemy = the other team)
- **Settings / Configs:** theme, sounds, saved configs

`python build.py` writes the module list into loader.lua and bundles `dist/ScrdsxSiege.lua`. Probes live in `tools/probes`.
