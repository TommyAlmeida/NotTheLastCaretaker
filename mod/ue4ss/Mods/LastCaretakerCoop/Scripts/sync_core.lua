-- The Last Caretaker Co-op - unofficial multiplayer mod, MIT license
-- World synchronization core. No Unreal calls here: everything goes through `api`, so it can be tested outside the game.
-- Messages (fields separated by TAB):
--   D id label                       item destroyed / picked up
--   N id class x y z p y r items     item dropped (items = path=n;path=n)
--   M id x y z p y r                 item moved by hand
--   S key value                      state of a light / module / door / switch
--   V door 0..1                      door position while it is dragged
--   L lever value rest               lever position      O lever 0|1   the button really fired
--   H socket cable                   cable held by hand  C socket other|-|~  connected / disconnected
--   K platform distance              elevator position
--   i / b                            containers / boats: see boxes.lua and boats.lua
--   R socket                         cable removed       T socket x,y,z;...  cable shape
--   Q                                ask for the current situation
local C = {}
C.__index = C
local BURST, DESTROY_DELAY, SPAWN_DELAY, QUIET, LEVER_SPEED = 25, 0.5, 0.4, 1.5, 3.0

function C.new(api, tag)
  return setmetatable({
    api = api, tag = tag, connected = false,
    items = {}, l2n = {}, n2l = {}, tomb = {}, spawned = {}, quietDestroy = {},
    endQ = {}, newQ = {}, remoteQ = {}, states = {}, order = {}, idx = 0, shared = {},
    nextSpawnTry = 0, lastMove = 0, trail = {},
    doors = {}, posShared = {}, posT = {}, plats = {}, platShared = {}, movers = {}, seen = {}, modNewQ = {}, modEndQ = {}, modOwn = {}, modTomb = {}, modRemote = {}, modQuiet = {}, recent = {}, deferred = {}, levers = {}, levShared = {}, active = {}, nextShape = 0, baseline = {}, hand = nil, remoteHand = nil, handTry = 0, hasCable = {}, newTries = {}, socks = {}, sockOrder = {}, sockIdx = 0, links = {}, linkTry = {}, nextLink = 0, applied = {}
  }, C)
end

function C:net(pid) return self.l2n[pid] or pid end
function C:loc(net) return self.n2l[net] or net end
function C:send(...)
  if self.connected then self.api.send(table.concat({ ... }, "\t")) end
end

local RT = math.mininteger
local function idParts(pid)
  local v = math.tointeger(tonumber(pid))
  if v and v < 0 then
    local n = v - RT
    return n >> 24, n & 0xFFFFFF
  end
end
C.idParts = idParts
function C:note(pid)
  self.seen[pid] = true
  local g, n = idParts(pid)
  if g and n > (self.baseline[g] or -1) then self.baseline[g] = n end
end
function C:trusted(pid)
  local g, n = idParts(pid)
  if not g then return true end
  local b = self.baseline[g]
  return b == nil or n <= b
end

function C:allow(key, max)
  local now, a = self.api.now(), self.applied[key]
  if not a or now - a.t > 5 then
    self.applied[key] = { t = now, n = 1 }
    return true
  end
  a.n = a.n + 1
  if a.n == (max or 4) + 1 then self.api.log("too many commands, postponed: " .. key) end
  return a.n <= (max or 4)
end
function C:apply(key, s, v)
  if s.h.up then
    local mine = self.api.get(s.h)
    if mine and mine > v then
      self.shared[key], s.last = mine, mine
      if self:allow("U" .. key, 4) then self:send("S", key, mine) end
      return
    end
  end
  s.quiet = self.api.now() + QUIET
  s.last = v
  self.deferred[key] = nil
  if self.api.get(s.h) ~= v then
    if self:allow(key, 12) then self.api.set(s.h, v) else self.deferred[key] = self.api.now() + 2 end
  end
end
function C:tickDeferred(now)
  for key, t in pairs(self.deferred) do
    if now >= t then
      local s, want = self.states[key], self.shared[key]
      if not s or want == nil then self.deferred[key] = nil else
        s.quiet = now + QUIET
        s.last = want
        self.deferred[key] = nil
        if self.api.get(s.h) ~= want then
          self.applied[key] = nil
          self.api.set(s.h, want)
        end
      end
    end
  end
end
function C:tombMatch(pid, h, net)
  local t = self.tomb[net]
  if not t then return false end
  if t == true or not idParts(pid) then return true end
  local l = self.api.label(h)
  return not l or l == t
end

function C:itemBegin(pid, h, isNew)
  self.endQ[pid] = nil
  self.items[pid] = h
  if self:tombMatch(pid, h, self:net(pid)) then
    self.quietDestroy[pid] = true
    self.api.destroy(h)
    return
  end
  if isNew and not self.l2n[pid] and not (self.api.privateLoot and self.api.privateLoot(h)) then self.newQ[pid] = self.api.now() + SPAWN_DELAY end
end

function C:itemEnd(pid, reason, label)
  self.items[pid] = nil
  if reason ~= 0 then self.newQ[pid] = nil; return end
  if self.quietDestroy[pid] then self.quietDestroy[pid] = nil; return end
  if self.newQ[pid] then self.newQ[pid] = nil; return end
  if not self.l2n[pid] and not self:trusted(pid) then return end
  self.endQ[pid] = { t = self.api.now() + DESTROY_DELAY, label = label or "" }
end

function C:sendSpawn(n, r)
  self:send("N", n, r.class, r.x, r.y, r.z, r.p, r.w, r.r, r.items)
end

function C:flushItems(now)
  local due = {}
  local labels = {}
  for pid, e in pairs(self.endQ) do
    if now >= e.t then due[#due + 1] = pid; labels[pid] = e.label end
  end
  for _, pid in ipairs(due) do self.endQ[pid] = nil end
  if #due > BURST then
    self.api.log("ignored " .. #due .. " mass removals (loading?)")
  else
    for _, pid in ipairs(due) do
      local n = self:net(pid)
      self.tomb[n] = labels[pid] ~= "" and labels[pid] or true
      self.spawned[n] = nil
      self:send("D", n, labels[pid])
    end
  end
  for pid, t in pairs(self.newQ) do
    if now >= t then
      self.newQ[pid] = nil
      local h = self.items[pid]
      local rec = h and self.api.describe(h)
      local tries = (self.newTries[pid] or 0) + 1
      self.newTries[pid] = tries
      if h and not rec then

        if tries < 10 then self.newQ[pid] = now + SPAWN_DELAY else self.api.log("new item cannot be described " .. pid) end
      end
      if rec then
        local n = self.tag .. pid
        self.l2n[pid] = n
        self.n2l[n] = pid
        self.spawned[n] = pid
        self.recent[pid] = { t = now, items = rec.items, x = tonumber(rec.x), y = tonumber(rec.y), z = tonumber(rec.z) }
        self:sendSpawn(n, rec)
      end
    end
  end
end

function C:twin(n, r)
  local sig = {}
  for _, i in ipairs(r.items) do sig[#sig + 1] = i.path .. "=" .. string.format("%d", i.n) end
  sig = table.concat(sig, ";")

  if not sig:find("Trash_SUModule", 1, true) then return false end
  for pid, e in pairs(self.recent) do
    if self.api.now() - e.t > 6 or not self.items[pid] then self.recent[pid] = nil
    elseif e.items == sig and (e.x - r.x) ^ 2 + (e.y - r.y) ^ 2 + (e.z - r.z) ^ 2 < 250 * 250 then
      self.recent[pid] = nil
      self.n2l[n] = pid
      self.api.log("same item on both PCs: " .. sig)
      return true
    end
  end
  return false
end
function C:trySpawn(n, r)
  if self:twin(n, r) then return true end
  if r.at and self.api.now() < r.at and next(self.newQ) then return false end
  if not self.api.canSpawn(r) then return false end
  local pid, h = self.api.spawn(r)
  if not pid then return true end
  self.l2n[pid] = n
  self.n2l[n] = pid
  self.items[pid] = h
  self.newQ[pid] = nil
  self.spawned[n] = pid
  return true
end

function C:moves(now)
  if now - self.lastMove < 0.04 then return end
  self.lastMove = now
  local pid, h = self.api.grabbed()
  self.held = pid
  if pid and h then self.trail[pid] = now + (self.movers[pid] and 5 or 2) end
  for p, t in pairs(self.trail) do
    local it = self.items[p] or self.movers[p]
    if now > t or not it then
      self.trail[p] = nil
    elseif not self.newQ[p] and (self.l2n[p] or self:trusted(p)) then
      local r = self.api.pose(it)
      if r then self:send("M", self:net(p), r.x, r.y, r.z, r.p, r.w, r.r, r.f or "", self.held == p and "1" or "0") end
    end
  end
end

function C:moverAdd(key, h) self.movers[key] = h end
function C:moverRemove(key) self.movers[key] = nil end

-- fixed = built in place, not a loose object: it may still be the outline the player is aiming, so it is told
-- only once it has stayed put for a second
function C:modNew(key, fixed)
  self.modNewQ[key] = self.api.now() + (fixed and 1 or 0.5)
  self.modStill = self.modStill or {}
  self.modStill[key] = fixed and { n = 0 } or nil
end
function C:modEnd(key, reason)
  self.modNewQ[key] = nil
  if self.modStill then self.modStill[key] = nil end
  if reason ~= 0 then return end
  if self.modQuiet[key] then
    self.modQuiet[key] = nil
    return
  end
  self.modEndQ[key] = self.api.now() + 0.4
end
function C:modBegin(key, h)
  self.modEndQ[key] = nil
  self.modRemote[key] = nil
  if self.modTomb[key] then
    self.modQuiet[key] = true
    self.api.destroy(h)
    return true
  end
end
function C:sendMod(key)
  local h = self.movers[key]
  local r = h and self.api.modDescribe and self.api.modDescribe(h)
  if r then self:send("u", key, r.class, r.x, r.y, r.z, r.p, r.w, r.r, r.f or "") end
  return r ~= nil
end
function C:tickMods(now)
  for key, t in pairs(self.modNewQ) do
    if now >= t then
      local st = self.modStill and self.modStill[key]
      local h = st and self.movers[key]
      local r = h and self.api.modDescribe and self.api.modDescribe(h)
      local at = r and { tonumber(r.x), tonumber(r.y), tonumber(r.z), r.f or "" }
      if st then
        st.n = st.n + 1
        local was = st.at
        -- 3 cm of slack: on a boat the position is worked out from two moving things and never repeats exactly
        local same = at and was and at[4] == was[4] and math.abs(at[1] - was[1]) < 3 and math.abs(at[2] - was[2]) < 3 and math.abs(at[3] - was[3]) < 3
        if same then st.same = (st.same or 0) + 1 else st.same, st.at = 0, at end
      end
      -- still moving, or not registered yet: look again in half a second; after two minutes it is sent as it is
      if st and st.n < 240 and (st.same < 2 or not at) then
        self.modNewQ[key] = now + 0.5
      else
        self.modNewQ[key] = nil
        if self.modStill then self.modStill[key] = nil end
        if self:sendMod(key) then self.modOwn[key] = true end
      end
    end
  end
  local due = {}
  for key, t in pairs(self.modEndQ) do if now >= t then due[#due + 1] = key end end
  for _, key in ipairs(due) do
    self.modEndQ[key] = nil
    if #due <= 10 then
      self.modTomb[key] = true
      self.modOwn[key] = nil
      self:send("x", key)
    end
  end
  if now >= (self.nextMod or 0) then
    self.nextMod = now + 0.5
    for key, r in pairs(self.modRemote) do
      if self.movers[key] or self.modTomb[key] then self.modRemote[key] = nil
      elseif self.api.canSpawn(r) then
        self.modRemote[key] = nil
        self.api.modSpawn(key, r)
      end
    end
  end
end

function C:stateAdd(key, h)
  local s = self.states[key]
  if s then
    s.h = h
  else
    s = { h = h, quiet = 0 }
    self.states[key] = s
    if not self.inOrder then self.inOrder = {} end
    if not self.inOrder[key] then
      self.inOrder[key] = true
      self.order[#self.order + 1] = key
    end
  end
  local want = self.shared[key]
  if want ~= nil then
    self:apply(key, s, want)
  else
    s.last = self.api.get(h)
  end
end

function C:stateRemove(key) self.states[key] = nil end

function C:poll(budget, now)
  for _ = 1, math.min(budget, #self.order) do
    if #self.order == 0 then return end
    if self.idx >= #self.order then self.idx = 0 end
    self.idx = self.idx + 1
    local key = self.order[self.idx]
    local s = self.states[key]
    if not s then
      self.inOrder[key] = nil
      self.order[self.idx] = self.order[#self.order]
      self.order[#self.order] = nil
      self.idx = self.idx - 1
    else
      local v = self.api.get(s.h)
      if v ~= nil and s.last == nil then s.last = v end
      if v ~= nil and v ~= s.last then
        s.last = v
        local want = self.shared[key]
        if now < s.quiet and s.h.hold and want ~= nil and v ~= want then

          if self:allow("H" .. key, 6) then
            self.api.set(s.h, want)
            s.last = want
          end
        elseif now >= s.quiet then
          self.shared[key] = v
          self:send("S", key, v)
        end
      end
    end
  end
end

function C:doorAdd(key, h)
  self.doors[key] = { h = h, last = self.api.doorPos(h), quiet = 0, next = 0 }
  if self.posShared[key] then
    self.doors[key].target = self.posShared[key]
  end
end
function C:doorRemove(key) self.doors[key] = nil end
function C:tickDoors(now)
  for key, d in pairs(self.doors) do
    local p = self.api.doorPos(d.h)
    if p then
      if d.target then

        local diff = d.target - p
        if math.abs(diff) < 0.004 or (d.lastSet and math.abs(p - d.lastSet) > 0.2) then

          if math.abs(diff) < 0.004 and p ~= d.target then self.api.setDoorPos(d.h, d.target) end
          d.target, d.lastSet, d.quiet = nil, nil, now + 0.6
          d.last = self.api.doorPos(d.h)
        else
          local n = p + diff * 0.45
          if math.abs(d.target - n) < 0.01 then n = d.target end
          self.api.setDoorPos(d.h, n)
          d.lastSet, d.last, d.quiet = n, n, now + 0.6
        end
      elseif not d.last then
        d.last = p
      elseif math.abs(p - d.last) > 0.004 or (p ~= d.last and (p <= 0 or p >= 1)) then
        if now < d.quiet then
          d.last = p
        elseif now >= d.next then
          d.last, d.next = p, now + 0.06
          self.posShared[key] = p
          self:send("V", key, string.format("%.4f", p))
        end
      end
    end
  end
end
function C:recentPos(key)
  local t = self.posT[key]
  return t and self.api.now() - t < 2
end

function C:platAdd(key, h)
  local p = self.api.platPos(h)
  self.plats[key] = { h = h, last = p, seen = p, quiet = 0, next = 0, target = self.platShared[key], got = 0, rate = 0 }
end
function C:platRemove(key) self.plats[key] = nil end
function C:tickPlats(now, moving)
  for key, d in pairs(self.plats) do
    local p = (d.target or not moving) and self.api.platPos(d.h)
    if p then
      local dt = math.min(0.2, math.max(0, now - (d.t or now - 0.02)))
      d.t = now
      if d.target then

        local age = now - d.got
        local goal = age < 0.25 and d.target + d.rate * (age - 0.15) or d.target
        local diff = goal - p
        local own = d.set and math.abs(p - d.set) > 1.5
        if math.abs(diff) < 1 and age >= 0.25 then
          if age > 0.5 then d.target, d.set = nil, nil end
        elseif own and math.abs(diff) < 250 and diff * (p - d.set) > 0 then

        else

          local going = age < 0.25 and d.rate ~= 0
          local v = (going and d.rate or 0) + diff * 4
          if not going and math.abs(v) < 20 then v = diff > 0 and 20 or -20 end
          local move = v * dt
          local n
          if math.abs(diff) > 3000 or (not going and math.abs(move) >= math.abs(diff)) then n = goal else n = p + move end
          self.api.setPlat(d.h, n)
          p = self.api.platPos(d.h) or n
        end
        d.set, d.last, d.quiet = p, p, now + 0.8
      elseif now < d.quiet or d.last == nil then
        d.last = p
      elseif (math.abs(p - d.last) > 1 or (d.stop and math.abs(p - d.last) > 0.01)) and now >= d.next then
        d.last, d.next, d.stop = p, now + 0.08, now + 0.1
        self.platShared[key] = p
        self:send("K", key, string.format("%.2f", p))
      elseif d.stop and now >= d.stop then
        d.stop = nil
        self:send("K", key, string.format("%.2f", p))
      end
    end
  end
end

function C:leverAdd(key, h)
  local v, r = self.api.lever(h)
  local l = { h = h, v = v, r = r, quiet = 0, next = 0, on = self.api.leverOn(h), onQuiet = 0 }
  self.levers[key] = l
  local s = self.levShared[key]
  if s then
    l.v, l.r, l.quiet = s.v, s.r, self.api.now() + 0.6
    self.api.setLever(h, s.v, s.r)
  end
end
function C:leverRemove(key) self.levers[key] = nil end
function C:tickLevers(now)
  for key, l in pairs(self.levers) do
    local on = self.api.leverOn(l.h)
    if on ~= nil and on ~= l.on then
      l.on = on
      if now >= l.onQuiet then self:send("O", key, on and "1" or "0") end
    end
    local v, r = self.api.lever(l.h)
    if v and l.target then
      local d = l.target - v
      local step = LEVER_SPEED * math.min(0.1, math.max(0.02, now - (l.t or now - 0.04)))
      l.t = now
      v = math.abs(d) <= step and l.target or v + (d > 0 and step or -step)
      self.api.setLever(l.h, v, l.target)
      l.v, l.r, l.quiet = v, l.target, now + 0.6
      if v == l.target then l.target, l.t = nil, nil end
    elseif v then
      if now < l.quiet or l.v == nil then
        l.v, l.r = v, r
      elseif now >= l.next and (math.abs(v - l.v) > 0.01 or math.abs(r - l.r) > 0.01) then
        l.v, l.r, l.next = v, r, now + 0.06
        self.levShared[key] = { v = v, r = r }
        self:send("L", key, string.format("%.3f", v), string.format("%.3f", r))
      end
    end
  end
end

function C:touch(key) self.active[key] = self.api.now() + 4 end
function C:tickShapes(now)
  if not self.connected or now < self.nextShape then return end
  self.nextShape = now + 0.12
  local hk = self.hand and self.hand ~= "-" and self.hand:match("^[^\t]+")
  if hk then self:touch(hk) end
  for key, t in pairs(self.active) do
    local s = self.socks[key]
    if now > t or not s then
      self.active[key] = nil
    else
      local pts = self.api.shape(s.h)
      if pts then self:send("T", key, pts) end
    end
  end
end

function C:sockAdd(key, h)
  if not self.socks[key] then self.sockOrder[#self.sockOrder + 1] = key end
  self.socks[key] = { h = h, last = self.api.peer(h), has = self.api.hasCable(h), quiet = 0 }
  if self.links[key] then self.linkTry[key] = 0 end
end
function C:sockRemove(key)
  self.socks[key] = nil
  for i, k in ipairs(self.sockOrder) do
    if k == key then table.remove(self.sockOrder, i); break end
  end
end
function C:adopt(key)
  local s = self.socks[key]
  if not s then return end
  s.quiet = self.api.now() + QUIET
  s.last = self.api.peer(s.h)
  s.has = self.api.hasCable(s.h)
end
function C:pollSocks(budget, now)
  for _ = 1, math.min(budget, #self.sockOrder) do
    if self.sockIdx >= #self.sockOrder then self.sockIdx = 0 end
    self.sockIdx = self.sockIdx + 1
    local k = self.sockOrder[self.sockIdx]
    local s = self.socks[k]
    if s then
      local p, has = self.api.peer(s.h), self.api.hasCable(s.h)
      if now < s.quiet then
        s.last, s.has = p, has
      else
        if p and s.last == nil then s.last = p end
        if s.has == nil then s.has = has end
        if p and p ~= s.last then
          local old = s.last
          s.last = p

          if p ~= "-" or old == "@" or (old and self.socks[old]) then
            local v = p
            if p == "-" and has then v = "~" end
            self.links[k] = v
            self.linkTry[k] = nil
            if p == "-" or k < p or not self.socks[p] then self:send("C", k, v) end
            if p ~= "-" then
              if self.active[p] then self:touch(p) elseif k < p or not self.socks[p] then self:touch(k) end
            elseif has then
              self:touch(k)
            end
          end
        end
        if has ~= nil and has ~= s.has then
          s.has = has
          if not has then self:send("R", k) end
        end
      end
    end
  end
end

function C:pollHand()
  local k, item = self.api.hand()
  local v = k and (k .. "\t" .. (item or "")) or "-"
  if v ~= self.hand and not (v == "-" and self.hand == nil) then
    self.hand = v
    self:send("H", v)
  end
end
function C:tryLink(k, p, now)
  local a = self.socks[k]
  if not a then return true end
  local cur = self.api.peer(a.h)
  if p == "@" then
    self.dropAt = nil
    self:adopt(k)
    return true
  end
  if p == "~" then
    if self.worn == k then self.dropAt, self.worn = self.api.now(), nil end
    return true
  end
  if p == "-" and self.worn == k then self.dropAt, self.worn = self.api.now(), nil end
  if p == "~" then return true end
  if p == "-" then
    if cur and cur ~= "-" and self:allow("C" .. k) then
      local hold = self.remoteHand and self.remoteHand.key == cur
      self.api.unlink(a.h, hold)
      self:adopt(cur)
    end
    self:adopt(k)
    return true
  end
  local b = self.socks[p]
  if not b then return false end
  if cur ~= p then
    if cur and cur ~= "-" then self.api.unlink(a.h); self:adopt(cur) end
    local bc = self.api.peer(b.h)
    if bc and bc ~= "-" then self.api.unlink(b.h); self:adopt(bc) end
    self.api.link(a.h, b.h, (self.linkTry[k] or 0) >= 8)
  end
  self:adopt(k)
  self:adopt(p)
  return self.api.peer(a.h) == p
end
function C:doLinks(now)
  if now < self.nextLink then return end
  self.nextLink = now + 0.5
  local r = self.remoteHand
  if r and r.tries < 6 and self.socks[r.key] then
    r.tries = r.tries + 1
    local s = self.socks[r.key]
    local peer = self.api.peer(s.h)
    if self.api.hold(s.h, r.item, peer and self.socks[peer] and self.socks[peer].h) then r.tries = 99 end
    self:adopt(r.key)
    if peer then self:adopt(peer) end
  end
  for k, n in pairs(self.linkTry) do
    local p = self.links[k]
    if not p or self:tryLink(k, p, now) then
      self.linkTry[k] = nil
    elseif n >= 20 then
      self.api.log("cable cannot be connected: " .. k .. " -> " .. p)
      self.linkTry[k] = nil
    else
      self.linkTry[k] = n + 1
    end
  end
end

function C:setConnected(on)
  if on == self.connected then return end
  self.connected = on
  if on then self:send("Q", self.tag) end
end
function C:snapshot()
  for n, l in pairs(self.tomb) do self:send("D", n, l == true and "" or l) end
  for k, p in pairs(self.links) do if p ~= "@" then self:send("C", k, p) end end
  if self.hand and self.hand ~= "-" then self:send("H", self.hand) end
  for k, p in pairs(self.posShared) do self:send("V", k, string.format("%.4f", p)) end
  for k, v in pairs(self.shared) do self:send("S", k, v) end
  for k, p in pairs(self.platShared) do self:send("K", k, string.format("%.2f", p)) end
  for k, l in pairs(self.levShared) do self:send("L", k, string.format("%.3f", l.v), string.format("%.3f", l.r)) end
  for k in pairs(self.modTomb) do self:send("x", k) end
  for k in pairs(self.modOwn) do self:sendMod(k) end
  for n, pid in pairs(self.spawned) do
    local r = self.items[pid] and self.api.describe(self.items[pid])
    if r then self:sendSpawn(n, r) end
  end
end

local function split(l)
  local t = {}
  for f in (l .. "\t"):gmatch("([^\t]*)\t") do t[#t + 1] = f end
  return t
end
local function path(s)
  return s and s:match("^/[%w_/%.%-]+$") and (s:find("^/Game/") or s:find("^/Script/Voyage%.")) and s
end
local function num(s)
  local n = tonumber(s)
  if n and n == n and n > -1e9 and n < 1e9 then return n end
end
local function pose(f, i)
  local r = { x = num(f[i]), y = num(f[i + 1]), z = num(f[i + 2]), p = num(f[i + 3]), w = num(f[i + 4]), r = num(f[i + 5]) }
  return r.x and r.y and r.z and r.p and r.w and r.r and r
end

function C:receive(line)
  local f = split(line)
  local t, id = f[1], f[2]
  if not id or id == "" then return end
  if t == "D" then
    local pid = self:loc(id)
    if not self.n2l[id] and not self:trusted(id) then return end
    local label = f[3] and f[3] ~= "" and f[3] or true
    local h0 = self.items[pid]
    if h0 and label ~= true and idParts(pid) then
      local mine = self.api.label(h0)
      if mine and mine ~= label and not self.n2l[id] then
        self.api.log("id conflict, item kept: " .. id)
        return
      end
    end
    self.tomb[id] = label
    self.spawned[id] = nil
    self.remoteQ[id] = nil
    self.newQ[pid] = nil
    self.endQ[pid] = nil
    local h = self.items[pid]
    if h then
      self.quietDestroy[pid] = true
      self.api.destroy(h)
    end
  elseif t == "V" then
    local v = num(f[3])
    if not v or v < 0 or v > 1 then return end
    self.posShared[id] = v
    self.posT[id] = self.api.now()
    local d = self.doors[id]
    if d then d.target, d.lastSet = v, nil end
  elseif t == "Q" then
    self:snapshot()
  elseif t == "K" then
    local v = num(f[3])
    if not v or v < -1e6 or v > 1e6 then return end
    self.platShared[id] = v
    local d = self.plats[id]
    if d then
      local now = self.api.now()
      local gap = now - d.got
      d.rate = d.lastGot and gap > 0.02 and gap < 0.6 and (v - d.lastGot) / gap or 0
      d.target, d.lastGot, d.got = v, v, now
    end
  elseif t == "L" then
    local v, r = num(f[3]), num(f[4])
    if not v or not r or v < -1.01 or v > 1.01 or r < -1.01 or r > 1.01 then return end
    self.levShared[id] = { v = v, r = r }
    local l = self.levers[id]
    if l then

      l.target = math.abs(v - r) > 0.02 and r or v
      l.quiet = self.api.now() + 0.6
    end
  elseif t == "O" then
    local l = self.levers[id]
    if l and (f[3] == "0" or f[3] == "1") and self:allow("O" .. id, 20) then
      l.onQuiet = self.api.now() + 1
      self.api.trip(l.h, f[3] == "1")
      l.on = self.api.leverOn(l.h)
    end
  elseif t == "T" then
    local s = self.socks[id]
    if not s or not f[3] then return end
    self.active[id] = nil
    local pts = {}
    for x, y, z in f[3]:gmatch("([^,;]+),([^,;]+),([^,;]+)") do
      x, y, z = num(x), num(y), num(z)
      if not (x and y and z) or #pts >= 400 then return end
      pts[#pts + 1] = { x, y, z }
    end
    if #pts >= 2 then self.api.setShape(s.h, pts, num(f[4])) end
  elseif t == "H" then
    if id == "-" then

      local r = self.remoteHand
      self.remoteHand = nil
      if r and not self.linkTry[r.key] then self.dropAt = self.api.now() + 0.7 end
    elseif #id <= 400 then
      self.remoteHand = { key = id, item = path(f[3]) or nil, tries = 0 }
      self.dropAt = nil
      self.nextLink = 0
    end
  elseif t == "R" then
    local s = self.socks[id]
    if self.worn == id then self.worn = nil end
    if self.remoteHand and self.remoteHand.key == id then self.remoteHand = nil end
    if s and self.api.hasCable(s.h) and self:allow("R" .. id) then
      local peer = self.api.peer(s.h)

      if peer and peer ~= "-" then self.api.unlink(s.h, self.remoteHand and self.remoteHand.key == peer); self:adopt(peer)
      else self.api.removeCable(s.h) end
      self:adopt(id)
    end
  elseif t == "C" then
    local p = f[3]
    if not p or p == "" or #id > 400 or #p > 400 then return end
    self.links[id] = p
    self.linkTry[id] = 0
    if p == "@" then
      self.worn = id
      self.dropAt = nil
    end
    self.nextLink = 0
  elseif t == "S" then
    local v = num(f[3])
    if not v then return end
    self.shared[id] = v
    local s = self.states[id]
    if s then
      self:apply(id, s, v)

      local base = v == 1 and id:match("^(.*)#fix$")
      if base then
        for _, suffix in ipairs({ "#mod", "#switch", "#door" }) do
          local k = base .. suffix
          if self.states[k] and self.shared[k] ~= nil then self.deferred[k] = self.api.now() + 0.6 end
        end
      end
    end
  elseif t == "N" then
    local r = pose(f, 4)
    if not r or not path(f[3]) or self.n2l[id] or self.tomb[id] then return end
    r.class, r.items = f[3], {}
    for p, n in (f[10] or ""):gmatch("([^=;]+)=(%d+)") do
      if path(p) and #r.items < 64 then r.items[#r.items + 1] = { path = p, n = math.min(math.tointeger(tonumber(n)) or 1, 9999) } end
    end
    if #r.items > 0 then
      r.at = self.api.now() + 0.6
      self.remoteQ[id] = r
      self.nextSpawnTry = 0
    end
  elseif t == "u" then
    local r = pose(f, 4)
    if not r or not path(f[3]) or #id > 400 or self.modTomb[id] or self.movers[id] then return end
    r.class = f[3]
    if f[10] and f[10] ~= "" then
      r.f = f[10]
      r = self.api.world and self.api.world(r)
      if not r then return end
      r.class = f[3]
    end
    self.modRemote[id] = r
    self.nextMod = 0
  elseif t == "x" then
    if #id > 400 then return end
    self.modTomb[id] = true
    self.modRemote[id] = nil
    self.modNewQ[id] = nil
    self.modOwn[id] = nil
    self.modEndQ[id] = nil
    local h = self.movers[id]
    if h then
      self.modQuiet[id] = true
      self.api.destroy(h)
    end
  elseif t == "M" then
    local r = pose(f, 3)
    if not r then return end
    if f[9] and f[9] ~= "" then
      r.f = f[9]
      r = self.api.world and self.api.world(r)
      if not r then return end
    end
    r.held = f[10] ~= "0"
    local q = self.remoteQ[id]
    if q then
      q.x, q.y, q.z = r.x, r.y, r.z
      return
    end
    local pid = self:loc(id)
    local it = self.items[pid] or self.movers[pid]
    if it and not (self.trail[pid] and self.held == pid) and (self.n2l[id] or self:trusted(id)) then
      self.trail[pid] = nil
      self.remoteT = self.remoteT or {}
      self.remoteT[pid] = self.api.now()
      self.api.move(it, r)
    end
  end
end

function C:tick()
  local now = self.api.now()
  self:flushItems(now)
  self:poll(60, now)
  self:tickDoors(now)
  self:tickPlats(now)
  self:tickDeferred(now)
  self:tickLevers(now)
  self:pollHand()
  self:pollSocks(60, now)
  if self.dropAt and now >= self.dropAt then
    self.dropAt = nil
    self.api.drop()
  end
  self:doLinks(now)
  self:tickShapes(now)
  self:moves(now)
  self:tickMods(now)
  if now >= self.nextSpawnTry then
    self.nextSpawnTry = now + (next(self.newQ) and 0.2 or 1)
    for n, r in pairs(self.remoteQ) do
      if self:trySpawn(n, r) then self.remoteQ[n] = nil end
    end
  end
end

return C
