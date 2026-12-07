-- Offline check of mobs.lua: a roaming creature (a shark) killed on one PC dies on the other, whoever killed it.
-- Run with Lua 5.4:  lua tests/test_npc_death.lua mod/ue4ss/Mods/LastCaretakerCoop/Scripts/mobs.lua
local Mobs = dofile(arg[1])
local bad = 0
local function check(name, got, want)
  if got == want then print("ok   " .. name) else print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want)); bad = bad + 1 end
end
local SHARK = "/Game/Blueprints/NPC/BP_NPC_Shark.BP_NPC_Shark_C"

-- one fake PC; a creature is a table { alive, gone (being removed by the game), x }
local clock = 0
local function pc(isHost)
  local w = { out = {}, killed = {}, spawned = {}, destroyed = {} }
  local api = {
    now = function() return clock end, log = function() end, connected = function() return true end,
    send = function(...) w.out[#w.out + 1] = { ... } end,
    pos = function() return { x = 0, y = 0, z = 0 } end,
    active = function() return {} end,
    addr = function(h) return h end,
    npcAlive = function(h) if h.gone then return nil end return h.alive end,
    npcDead = function(h) return not h.alive end,
    npcClass = function() return SHARK end,
    npcPose = function(h) return { x = h.x, y = 0, z = 0, w = 0 } end,
    npcMove = function(h, x) h.x = x end,
    npcKill = function(h) h.alive = false; w.killed[#w.killed + 1] = h end,
    npcDestroy = function(h) h.gone = true; w.destroyed[#w.destroyed + 1] = h end,
    nearPeer = function() return false end,
    canSpawnNpc = function() return true end,
    npcSpawn = function(_, x) local h = { alive = true, x = x }; w.spawned[#w.spawned + 1] = h; return h end,
  }
  w.m = Mobs.new(api)
  w.m.host = isHost
  return w
end
local function deliver(from, to)
  local q = from.out
  from.out = {}
  for _, f in ipairs(q) do to.m:receive(f) end
end
local function step(h, c, n)
  for _ = 1, n or 1 do
    clock = clock + 0.2
    h.m:tick(); c.m:tick()
    deliver(h, c); deliver(c, h)
  end
end
local function sent(w, letter)
  local n = 0
  for _, f in ipairs(w.log or {}) do if f[1] == letter then n = n + 1 end end
  return n
end
local function record(w)
  w.log = {}
  local send = w.m.api.send
  w.m.api.send = function(...) w.log[#w.log + 1] = { ... }; send(...) end
end

-- 1. the host's shark dies and the game removes it before the regular look sees it dead
local h, c = pc(true), pc(false)
record(h)
local shark = { alive = true, x = 100 }
h.m:npcLoose(shark)
step(h, c, 3)
check("friend got a copy of the shark", #c.spawned, 1)
shark.alive, shark.gone = false, true
h.m:looseEnd(shark, shark)
step(h, c, 2)
check("host said it died", sent(h, "Y"), 1)
check("host did not say it merely left", sent(h, "o"), 0)
check("friend's copy was killed", #c.killed, 1)

-- 2. the friend kills its copy of the host's shark: the death event tells the host
local h2, c2 = pc(true), pc(false)
local shark2 = { alive = true, x = 100 }
h2.m:npcLoose(shark2)
step(h2, c2, 3)
local copy = c2.spawned[1]
c2.m:npcLoose(copy) -- the game registers the copy like any creature
copy.alive = false
c2.m:npcDied(copy)
step(h2, c2, 1)
check("host's shark was killed", h2.killed[1], shark2)
-- the copy's body goes away; the host keeps streaming for a moment
copy.gone = true
c2.m:looseEnd(copy, copy)
h2.m.api.send("n", "s1", SHARK, "100", "0", "0", "0")
step(h2, c2, 3)
check("friend did not make a new copy of the dead shark", #c2.spawned, 1)

-- 3. a creature that only walks out of range is still reported as gone, not dead
local h3, c3 = pc(true), pc(false)
record(h3)
local shark3 = { alive = true, x = 100 }
h3.m:npcLoose(shark3)
step(h3, c3, 3)
shark3.gone = true
h3.m:looseEnd(shark3, shark3)
step(h3, c3, 2)
check("left the area: no death told", sent(h3, "Y"), 0)
check("left the area: told as gone", sent(h3, "o"), 1)
check("friend's copy removed, not killed", #c3.killed, 0)

if bad > 0 then print("ERRORS " .. bad); os.exit(1) end
print("ALL OK")
