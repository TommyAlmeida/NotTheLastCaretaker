-- Offline check of sync_core.lua: something built in place is told to the other PC only once it stays put,
-- a loose object is told after half a second as before.
-- Run with Lua 5.4:  lua tests/test_built_in_place.lua mod/ue4ss/Mods/LastCaretakerCoop/Scripts/sync_core.lua
local Core = dofile(arg[1])
local bad = 0
local function check(name, got, want)
  if got == want then print("ok   " .. name) else print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want)); bad = bad + 1 end
end

local now, out = 0, {}
local api = {
  now = function() return now end, log = function() end,
  send = function(l) out[#out + 1] = l end,
  canSpawn = function() return true end, modSpawn = function() end, destroy = function() end,
  modDescribe = function(h)
    return { class = "/Game/Blueprints/X.X_C", x = string.format("%.2f", h.x), y = "0.00", z = "0.00", p = "0", w = "0", r = "0", f = h.boat }
  end,
}
local core = Core.new(api, "H")
core.connected = true
local function told(key)
  local n = 0
  for _, l in ipairs(out) do if l:sub(1, 2) == "u\t" and l:find(key, 1, true) then n = n + 1 end end
  return n
end
local function run(seconds, each)
  for _ = 1, math.floor(seconds / 0.1 + 0.5) do
    now = now + 0.1
    if each then each() end
    core:tickMods(now)
  end
end

-- a loose battery: told after half a second
local battery = { x = 10 }
core:moverAdd("newH1:Battery", battery)
core:modNew("newH1:Battery", false)
run(0.4)
check("loose object not told at once", told("newH1"), 0)
run(0.3)
check("loose object told after half a second", told("newH1"), 1)

-- an extender still being aimed: it moves, nothing is told; it stops, it is told once
local ext = { x = 0, boat = "BP_Boat_Barge_C" }
core:moverAdd("newH2:Extender", ext)
core:modNew("newH2:Extender", true)
run(4, function() ext.x = ext.x + 20 end)
check("moving outline not told", told("newH2"), 0)
-- placed: only the boat's wobble is left
local flip = 1
run(3, function() flip = -flip; ext.x = ext.x + flip * 0.8 end)
check("told once it stays put", told("newH2"), 1)
check("told with its boat", out[#out]:find("BP_Boat_Barge_C", 1, true) ~= nil, true)
run(3)
check("told only once", told("newH2"), 1)

-- cancelled while aiming: never told, and no removal is sent for something the other PC never had
local ghost = { x = 0 }
core:moverAdd("newH3:Panel", ghost)
core:modNew("newH3:Panel", true)
run(1, function() ghost.x = ghost.x + 20 end)
core:moverRemove("newH3:Panel")
core:modEnd("newH3:Panel", 0)
run(3)
check("cancelled outline never told", told("newH3"), 0)

if bad > 0 then print("ERRORS " .. bad); os.exit(1) end
print("ALL OK")
