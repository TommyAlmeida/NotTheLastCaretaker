-- The Last Caretaker Co-op - unofficial multiplayer mod, MIT license
-- Egg sacks, swarm monsters and NPCs. No Unreal calls here: everything goes through `api`, so it can be tested offline.
-- Messages (TAB separated):
--   Z egg amount               egg sack damaged
--   G egg                      egg sack burst
--   F egg                      egg sack completely removed
--   W id=x,y,z;id=x,y,z...     positions of the monsters born on the sender
--   X id                       monster died
--   U npc x y z yaw            NPC position (host only)
--   Y npc                      NPC died
--   n id class x y z yaw       monster without a fixed id, controlled by the host (born from a sack or a spawner)
--   o id                       that monster left the host's world (unloaded, not dead)
-- Monsters are never created through Lua (the game struct has hidden fields): the egg really bursts on both PCs
-- and the monsters born there are paired one to one.
local M = {}
M.__index = M
local BIRTH_TIME, BIRTH_RADIUS, LOOT_TIME, LOOT_RADIUS = 6, 1500, 4, 900

function M.new(api)
  return setmetatable({ api = api, host = false, eggs = {}, lateEggs = {}, events = {}, seen = nil, mine = {}, idOf = {},
    mirror = {}, mirrorOf = {}, npcs = {}, loot = {}, nextEgg = 0, nextSwarm = 0, nextNpc = 0, last = {}, gone = {},
    loose = {}, looseOf = {}, looseN = 0, mirrorAddr = {}, mine2 = {} }, M)
end

local function near(a, b, r)
  return (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2 <= r * r
end

-- loot dropped here belongs to each player: it is not shared, so nothing is duplicated
function M:lootWindow(pos)
  if pos then self.loot[#self.loot + 1] = { p = pos, t = self.api.now() + LOOT_TIME } end
end
function M:isPrivateLoot(pos)
  local now, keep, hit = self.api.now(), {}, false
  for _, l in ipairs(self.loot) do
    if now <= l.t then
      keep[#keep + 1] = l
      if pos and near(pos, l.p, LOOT_RADIUS) then hit = true end
    end
  end
  self.loot = keep
  return hit
end

-- ---------- egg sacks ----------
function M:eggAdd(key, h)
  self.eggs[key] = { h = h, dead = self.api.eggDead(h), pos = self.api.pos(h), health = self.api.eggHealth(h), quiet = 0 }
  if self.lateEggs[key] then
    self.lateEggs[key] = nil
    if not self.eggs[key].dead then self.api.hideEgg(h) end
    self.eggs[key].dead = true
  end
end
function M:eggRemove(key, reason)
  local e = self.eggs[key]
  self.eggs[key] = nil
  if e and reason == 0 then
    if not e.dead then self:localBurst(key, e) end
    if not e.removing then self.api.send("F", key) end
  end
end
function M:openEvent(key, pos, owner)
  self:lootWindow(pos)
  if self.api.onEvent then self.api.onEvent(pos) end
  for id in pairs(self.gone) do
    if id:sub(1, #key + 1) == key .. "#" then self.gone[id] = nil end
  end
  self.events[key] = { pos = pos, t = self.api.now(), owner = owner, n = 0, free = {} }
end
function M:localBurst(key, e)
  e.dead = true
  self.api.log("egg burst: " .. key)
  self:openEvent(key, e.pos, true)
  self.api.send("G", key)
end
-- The sack burst on both PCs at the same moment: each took its monsters as its own and gave them the same ids,
-- so a kill here removed a different monster there. The host's are the real ones: mine become copies that pair
-- with the host's by position, and the ones left over are removed like any surplus.
function M:yieldEvent(key, e)
  local prefix, moved = key .. "#", {}
  for pk, id in pairs(self.mine) do
    if id:sub(1, #prefix) == prefix then moved[#moved + 1] = pk end
  end
  local ev = self.events[key]
  if #moved == 0 and not (ev and ev.owner) then return end
  if not ev then
    ev = { pos = e.pos, n = 0, free = {} }
    self.events[key] = ev
  end
  ev.owner, ev.t = false, self.api.now()
  for _, pk in ipairs(moved) do
    local id = self.mine[pk]
    self.mine[pk], self.idOf[id], self.last[id] = nil, nil, nil
    ev.free[#ev.free + 1] = pk
  end
  self.api.log("egg burst on both PCs at once: " .. #moved .. " monsters here now follow the host's")
end
function M:tickEggs(now)
  for key, e in pairs(self.eggs) do
    local d = self.api.eggDead(e.h)
    if e.check and now >= e.check then
      e.check = nil
      if d == false then
        e.step = (e.step or 0) + 1
        if e.step <= 2 then
          self.api.burst(e.h, e.step * 10)
          e.check = now + 0.4
        else
          self.api.forceBurst(e.h)
        end
      end
    end
    local hp = self.api.eggHealth(e.h)
    if hp and e.health and not e.dead and hp < e.health - 0.01 then
      self.api.send("Z", key, string.format("%.3f", e.health - hp))
      e.health = hp
    elseif now >= e.quiet then
      e.health = hp -- regeneration
    end
    if d == true and not e.dead then
      self:localBurst(key, e)
    elseif d == false and e.dead and not e.remote then
      e.dead = false -- grown back
    elseif d == false and e.remote and now - e.remote > 10 then
      e.dead, e.remote = false, nil
    end
  end
end

-- ---------- swarm ----------
function M:closestEvent(p, now)
  local best, bd
  for key, ev in pairs(self.events) do
    if now - ev.t <= BIRTH_TIME and near(p, ev.pos, BIRTH_RADIUS) then
      local d = (p.x - ev.pos.x) ^ 2 + (p.y - ev.pos.y) ^ 2 + (p.z - ev.pos.z) ^ 2
      if not bd or d < bd then best, bd = key, d end
    end
  end
  return best
end
function M:pair(id, pk)
  self.mirror[id] = pk
  self.mirrorOf[pk] = id
end
function M:tickSwarm(now)
  local list = self.api.active()
  if not list then return end
  local alive = {}
  for _, pk in ipairs(list) do alive[pk] = true end
  if self.seen then
    for pk in pairs(alive) do
      if not self.seen[pk] then
        local p = self.api.particle(pk)
        local key = p and self:closestEvent(p, now)
        if key then
          local ev = self.events[key]
          if ev.owner then
            ev.n = ev.n + 1
            local id = key .. "#" .. ev.n
            self.mine[pk], self.idOf[id] = id, pk
          else
            ev.free[#ev.free + 1] = pk
          end
        end
      end
    end
  end
  self.seen = alive
  -- mine: stream positions, report deaths
  local out = {}
  for pk, id in pairs(self.mine) do
    local p = alive[pk] and self.api.particle(pk)
    if not p then
      self.mine[pk], self.idOf[id] = nil, nil
      self:lootWindow(self.last[id])
      self.last[id] = nil
      self.api.send("X", id)
    else
      self.last[id] = p
      out[#out + 1] = string.format("%s=%.0f,%.0f,%.0f", id, p.x, p.y, p.z)
      if #out >= 40 then
        self.api.send("W", table.concat(out, ";"))
        out = {}
      end
    end
  end
  if #out > 0 then self.api.send("W", table.concat(out, ";")) end
  -- mirrors killed here by the local player
  for pk, id in pairs(self.mirrorOf) do
    if not alive[pk] then
      self.mirrorOf[pk], self.mirror[id] = nil, nil
      self.gone[id] = true -- a late position must not revive it
      self.api.send("X", id)
    end
  end
  -- surplus monsters born here that the other PC does not have
  for key, ev in pairs(self.events) do
    if now - ev.t > BIRTH_TIME + 2 then
      for _, pk in ipairs(ev.free) do
        if alive[pk] and not self.mirrorOf[pk] then
          self:lootWindow(self.api.particle(pk))
          self.api.kill(pk)
        end
      end
      if #ev.free > 0 then self.api.log("surplus monsters removed: " .. #ev.free) end
      self.events[key] = nil
    end
  end
end
function M:onPosition(id, x, y, z)
  if self.idOf[id] or self.gone[id] then return end
  local pk = self.mirror[id]
  if not pk then
    local key = id:match("^(.*)#%d+$")
    local ev = key and self.events[key]
    while ev and not ev.owner and #ev.free > 0 and not pk do
      local cand = table.remove(ev.free, 1)
      if self.seen and self.seen[cand] and not self.mirrorOf[cand] then pk = cand end
    end
    if not pk then return end
    self:pair(id, pk)
  end
  self.api.steer(pk, x, y, z)
end

-- ---------- NPCs ----------
function M:npcAdd(key, h) self.npcs[key] = { h = h, alive = self.api.npcAlive(h) } end
function M:npcRemove(key)
  local n = self.npcs[key]
  -- Removed by the game before the regular look saw it dead (a shark is gone at once): it was a death, not a
  -- creature that walked out of range. Told as such, or the other PC keeps it alive, or makes it again.
  if n and n.alive and self.api.npcDead and self.api.npcDead(n.h) then self:npcDied(nil, key) end
  self.npcs[key] = nil
  if n and n.loose and self.host and n.alive then self.api.send("o", key) end
end
-- this creature died here: from the game's death event, or noticed by the regular look
function M:npcDied(addr, key)
  local id = key or (addr and self.looseOf[addr])
  if not id or id == "own" then return end
  local n = self.npcs[id]
  if not n or not n.alive then return end
  n.alive = false
  self:lootWindow(self.api.pos(n.h))
  self.api.send("Y", id)
  if n.loose and not self.host then self.gone[id] = true end -- the host still streams it for a moment: no new copy
end
-- Monsters without a fixed id (born from sacks or random spawners): each PC makes different ones.
-- The host's are the real ones and appear on the friend as copies; the friend's own are removed when they are
-- near the host (the host has its own there), and kept where the host is far away.
local LOOSE_NEAR = 6000
function M:npcLoose(h)
  local addr = self.api.addr(h)
  if not addr or self.looseOf[addr] then return end
  if self.mirrorAddr[addr] then
    self.looseOf[addr] = self.mirrorAddr[addr]
    return
  end
  if self.host then
    self.looseN = self.looseN + 1
    local id = "s" .. self.looseN
    self.looseOf[addr] = id
    self.npcs[id] = { h = h, alive = self.api.npcAlive(h), loose = true, cls = self.api.npcClass(h) }
  else
    self.looseOf[addr] = "own"
    self.mine2[addr] = { h = h, t = self.api.now() + 0.5 }
  end
end
function M:looseEnd(h, addr)
  local id = addr and self.looseOf[addr]
  if not id then return end
  self.looseOf[addr], self.mine2[addr], self.mirrorAddr[addr] = nil, nil, nil
  if id ~= "own" then self:npcRemove(id) end
end
function M:tickOwnLoose(now)
  if self.host or not next(self.mine2) or not self.api.connected() then return end
  for addr, o in pairs(self.mine2) do
    if now >= o.t then
      o.t = now + 1
      if self.api.npcAlive(o.h) == true and self.api.nearPeer(o.h, LOOSE_NEAR) then
        self.mine2[addr] = nil
        self.api.npcDestroy(o.h)
      end
    end
  end
end
function M:tickNpcs(now)
  for key, n in pairs(self.npcs) do
    local a = self.api.npcAlive(n.h)
    if a == false and n.alive then
      self:npcDied(nil, key)
    elseif a == true then
      n.alive = true
      if self.host then
        local p = self.api.npcPose(n.h)
        if p then
          local l = n.sent
          if not l or math.abs(p.x - l.x) + math.abs(p.y - l.y) + math.abs(p.z - l.z) > 8 or now - n.sentT > 2 then
            n.sent, n.sentT = p, now
            local xs, ys, zs, ws = string.format("%.0f", p.x), string.format("%.0f", p.y), string.format("%.0f", p.z), string.format("%.0f", p.w)
            if n.loose then
              if n.cls then self.api.send("n", key, n.cls, xs, ys, zs, ws) end
            else
              self.api.send("U", key, xs, ys, zs, ws)
            end
          end
        end
      end
    end
  end
end

-- ---------- network ----------
local function num(s)
  local n = tonumber(s)
  if n and n == n and n > -1e9 and n < 1e9 then return n end
end
M.types = { Z = true, F = true, G = true, W = true, X = true, U = true, Y = true, n = true, o = true }
function M:receive(f)
  local t, id = f[1], f[2]
  if not id or id == "" or #id > 20000 then return end
  if t == "G" then
    if #id > 400 then return end
    local e = self.eggs[id]
    if not e then
      self.lateEggs[id] = true
    elseif self.api.eggDead(e.h) ~= true then -- the real state counts: here it may already have grown back
      local now = self.api.now()
      e.dead, e.remote, e.check, e.step, e.quiet = true, now, now + 0.4, 0, now + 2
      self:openEvent(id, e.pos, false)
      self.api.burst(e.h, 1)
    elseif not e.dead or e.hit then
      -- my copy already burst from the shared damage: its monsters belong to the other PC
      e.dead, e.remote = true, self.api.now()
      local ev = self.events[id]
      if not ev then self:openEvent(id, e.pos, false) end
    elseif not self.host then
      self:yieldEvent(id, e)
    end
    if e then e.hit = nil end
  elseif t == "Z" then
    local e, v = self.eggs[id], num(f[3])
    if e and v and v > 0 and v < 1e5 and not e.dead then
      local now = self.api.now()
      -- never let shared damage alone burst it: the burst has its own message
      local hp = self.api.eggHealth(e.h)
      if hp then v = math.min(v, hp - 0.5) end
      if v > 0.01 then
        e.quiet = now + 0.4
        self.api.hurt(e.h, v)
        -- what the remote hit is expected to remove is never sent back, even if the game applies it a frame later
        local after = self.api.eggHealth(e.h)
        e.health = after and hp and math.min(after, hp - v) or after
      end
    end
  elseif t == "F" then
    local e = self.eggs[id]
    if e then
      e.dead, e.removing = true, true
      self.api.removeEgg(e.h)
    end
  elseif t == "W" then
    for k, x, y, z in id:gmatch("([^=;]+)=([^,;]+),([^,;]+),([^,;]+)") do
      x, y, z = num(x), num(y), num(z)
      if x and y and z then self:onPosition(k, x, y, z) end
    end
  elseif t == "X" then
    self.gone[id] = true
    local pk = self.mirror[id]
    if pk then
      self.mirror[id], self.mirrorOf[pk] = nil, nil
    else
      pk = self.idOf[id]
      if pk then self.mine[pk], self.idOf[id] = nil, nil end
    end
    if pk then
      self:lootWindow(self.api.particle(pk))
      self.api.kill(pk)
    end
  elseif t == "U" then
    local n = self.npcs[id]
    local x, y, z, w = num(f[3]), num(f[4]), num(f[5]), num(f[6])
    if n and n.alive and not self.host and x and y and z and w then self.api.npcMove(n.h, x, y, z, w) end
  elseif t == "Y" then
    local n = self.npcs[id]
    if n and n.alive then
      n.alive = false
      self:lootWindow(self.api.pos(n.h))
      self.api.npcKill(n.h)
    end
    if #id <= 40 then self.gone[id] = true end
  elseif t == "n" then
    if self.host or #id > 40 or self.gone[id] then return end
    local cls = f[3]
    local x, y, z, w = num(f[4]), num(f[5]), num(f[6]), num(f[7])
    if not (cls and #cls < 300 and cls:match("^/Game/[%w_/%.%-]+$") and x and y and z and w) then return end
    local n = self.npcs[id]
    if n then
      if n.alive then self.api.npcMove(n.h, x, y, z, w) end
    elseif self.api.canSpawnNpc(x, y, z) then
      local h = self.api.npcSpawn(cls, x, y, z, w)
      local addr = h and self.api.addr(h)
      if addr then
        self.mirrorAddr[addr] = id
        self.npcs[id] = { h = h, alive = true, loose = true, mirror = true }
      end
    end
  elseif t == "o" then
    local n = self.npcs[id]
    if n and n.mirror then
      self.npcs[id] = nil
      local addr = self.api.addr(n.h)
      if addr then self.mirrorAddr[addr], self.looseOf[addr] = nil, nil end
      self.api.npcDestroy(n.h)
    end
  end
end

function M:tick()
  local now = self.api.now()
  if now >= self.nextEgg then
    self.nextEgg = now + 0.15
    self:tickEggs(now)
  end
  if now >= self.nextSwarm then
    self.nextSwarm = now + 0.1
    self:tickSwarm(now)
  end
  if now >= self.nextNpc then
    self.nextNpc = now + 0.15
    self:tickNpcs(now)
    self:tickOwnLoose(now)
  end
end

return M
