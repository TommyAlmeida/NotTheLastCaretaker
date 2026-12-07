-- Offline check of mobs.lua: an egg sack that bursts on both PCs at the same moment.
-- Run with Lua 5.4:  lua tests/test_mobs.lua mod/ue4ss/Mods/LastCaretakerCoop/Scripts/mobs.lua
local Mobs = dofile(arg[1])
local KEY = "42:BP_EggSack_C"
local bad = 0
local function check(name, got, want)
  if got == want then print("ok   " .. name) else print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want)); bad = bad + 1 end
end

-- one fake PC: an egg, a list of live monsters, an outbox
local clock = 0
local function pc(isHost, first)
  local w = { egg = { dead = false }, alive = {}, pos = {}, out = {}, killed = {}, steered = {}, next = first }
  local api = {
    now = function() return clock end,
    eggDead = function(h) return h.dead end,
    eggHealth = function() return 10 end,
    pos = function() return { x = 0, y = 0, z = 0 } end,
    hideEgg = function() end, burst = function(h) h.dead = true end, forceBurst = function(h) h.dead = true end,
    hurt = function() end, removeEgg = function() end, log = function() end,
    send = function(...) w.out[#w.out + 1] = { ... } end,
    active = function() local l = {} for pk in pairs(w.alive) do l[#l + 1] = pk end return l end,
    particle = function(pk) return w.alive[pk] and w.pos[pk] end,
    kill = function(pk) w.killed[pk] = true; w.alive[pk] = nil end,
    steer = function(pk, x, y, z) w.steered[pk] = { x = x, y = y, z = z } end,
  }
  w.m = Mobs.new(api)
  w.m.host = isHost
  w.spawn = function(n) for _ = 1, n do w.alive[w.next] = true; w.pos[w.next] = { x = w.next, y = 0, z = 0 }; w.next = w.next + 1 end end
  return w
end
local function deliver(from, to)
  local q = from.out
  from.out = {}
  for _, f in ipairs(q) do to.m:receive(f) end
end
local function step(h, c, dt)
  clock = clock + dt
  h.m:tick(); c.m:tick()
  deliver(h, c); deliver(c, h)
end
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

local h, c = pc(true, 100), pc(false, 200)
h.m:eggAdd(KEY, h.egg); c.m:eggAdd(KEY, c.egg)
step(h, c, 0.2)

-- the sack bursts on both PCs in the same instant: 8 monsters on the host, 9 on the guest
h.egg.dead, c.egg.dead = true, true
h.spawn(8); c.spawn(9)
for _ = 1, 10 do step(h, c, 0.2) end

check("host keeps its 8 monsters as the real ones", count(h.m.mine), 8)
check("guest owns none of them", count(c.m.mine), 0)
check("guest paired 8 copies with the host's", count(c.m.mirror), 8)

-- the host's monster #3 dies: on the guest the copy paired with #3 must die, nothing else
local hostPk = h.m.idOf[KEY .. "#3"]
local guestPk = c.m.mirror[KEY .. "#3"]
h.alive[hostPk] = nil
for _ = 1, 3 do step(h, c, 0.2) end
check("guest removed the copy of #3", c.killed[guestPk], true)
check("guest removed only that one", count(c.killed), 1)

-- the guest kills the copy of #5: on the host exactly #5 must die
local guest5, host5 = c.m.mirror[KEY .. "#5"], h.m.idOf[KEY .. "#5"]
c.alive[guest5] = nil
for _ = 1, 3 do step(h, c, 0.2) end
check("host removed its #5", h.killed[host5], true)
check("host removed only that one", count(h.killed), 1)

-- the ninth monster, which the host does not have, goes away as surplus
for _ = 1, 50 do step(h, c, 0.2) end
check("guest's extra monster removed", count(c.alive), 6)
check("host still has its other 6", count(h.alive), 6)

if bad > 0 then print("ERRORS " .. bad); os.exit(1) end
print("ALL OK")
