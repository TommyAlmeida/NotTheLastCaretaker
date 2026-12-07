-- The Last Caretaker Co-op - unofficial multiplayer mod, MIT license
-- Weather zones and the world clock. No Unreal calls here: everything goes through `api`, so it can be tested offline.
-- The game makes storms, rain and fog as zones it spawns at random around each player, so each PC had its own
-- (one player in a storm, the other in the sun, on the same boat). The host's zones are the real ones: it lists them
-- every two seconds, the friend removes its own random zones and keeps a copy of each of the host's.
-- Message (TAB separated):
--   k clock zone;zone;...     clock = the host's world time in seconds ("-" if unknown)
--     zone = id,class,preset,curve,x,y,z,radius,height,range,priority,multiplier,mask,time,length,scale,dynamic,
--            7 climate values,2 wind values
local M = {}
M.__index = M
local PERIOD, MAX_ZONES, MAX_FAILS, CLOCK_SLACK = 2, 16, 5, 20
local NUMBERS = 22 -- fields 5..26

function M.new(api)
  return setmetatable({ api = api, host = false, next = 0, copies = {}, proven = false, fails = 0, stopped = false,
    clockStep = 0, clockTold = false, removed = 0 }, M)
end

local function num(s)
  local n = tonumber(s)
  if n and n == n and n > -1e12 and n < 1e12 then return n end
end
local function assetPath(s) return s == "-" or (#s < 300 and s:match("^/[%w_/%.%-]+$") ~= nil) end

function M.encode(z)
  local t = { z.id, z.class, z.preset or "-", z.curve or "-",
    string.format("%.0f", z.x), string.format("%.0f", z.y), string.format("%.0f", z.z),
    string.format("%.1f", z.radius), string.format("%.1f", z.height), string.format("%.1f", z.range),
    string.format("%.3f", z.priority), string.format("%.4f", z.multiplier), string.format("%d", z.mask),
    string.format("%.2f", z.time), string.format("%.2f", z.length), string.format("%.4f", z.scale), z.dynamic and "1" or "0" }
  for i = 1, 7 do t[#t + 1] = string.format("%.4f", z.climate[i]) end
  for i = 1, 2 do t[#t + 1] = string.format("%.3f", z.wind[i]) end
  return table.concat(t, ",")
end

function M.decode(s)
  local f = {}
  for v in (s .. ","):gmatch("([^,]*),") do f[#f + 1] = v end
  if #f ~= 4 + NUMBERS then return end
  if #f[1] == 0 or #f[1] > 80 or not f[1]:match("^[%w_%-]+$") then return end
  if not f[2]:match("^/Game/[%w_/%.%-]+$") or #f[2] > 300 or not assetPath(f[3]) or not assetPath(f[4]) then return end
  local n = {}
  for i = 5, #f do
    n[i] = num(f[i])
    if not n[i] then return end
  end
  if n[8] < 0 or n[13] < 0 or n[13] > 255 then return end
  return { id = f[1], class = f[2], preset = f[3] ~= "-" and f[3] or nil, curve = f[4] ~= "-" and f[4] or nil,
    x = n[5], y = n[6], z = n[7], radius = n[8], height = n[9], range = n[10], priority = n[11], multiplier = n[12],
    mask = math.floor(n[13] + 0.5), time = n[14], length = n[15], scale = n[16], dynamic = n[17] ~= 0,
    climate = { n[18], n[19], n[20], n[21], n[22], n[23], n[24] }, wind = { n[25], n[26] } }
end

-- ---------- host ----------
function M:tick()
  local now = self.api.now()
  if not self.host or not self.api.connected() or now < self.next then return end
  self.next = now + PERIOD
  local out = {}
  for _, h in ipairs(self.api.zones() or {}) do
    local z = self.api.read(h)
    if z and #out < MAX_ZONES then out[#out + 1] = M.encode(z) end
  end
  local clock = self.api.clock()
  self.api.send("k", clock and string.format("%.1f", clock) or "-", table.concat(out, ";"))
end

-- ---------- friend ----------
function M:giveUp(why)
  self.fails = MAX_FAILS
  self.api.log("weather: copies of the host's zones do not work here (" .. why .. "); this PC keeps its own weather")
  for id, c in pairs(self.copies) do
    self.api.destroy(c.h)
    self.copies[id] = nil
  end
  if self.stopped then
    self.api.resumeSpawning()
    self.stopped = false
  end
end

function M:syncClock(host)
  local mine = self.api.clock()
  if not host or not mine or self.clockStep > 3 then return end
  local d = host - mine
  if math.abs(d) <= CLOCK_SLACK then
    if self.clockStep > 0 and not self.clockTold then
      self.clockTold = true
      self.api.log("world clock follows the host (method " .. self.clockStep .. ")")
    end
    return
  end
  -- first write the clock itself; if the game puts it back, move its offset; then stop trying
  self.clockStep = self.clockStep + 1
  self.clockTold = false
  if self.clockStep == 1 then
    self.api.log(string.format("world clock: %.0f s from the host's, setting it", d))
    self.api.setClock(host)
  elseif self.clockStep == 2 then
    self.api.log(string.format("world clock: still %.0f s off, moving its offset", d))
    self.api.shiftClock(d)
  else
    self.clockStep = 4
    self.api.log(string.format("world clock: cannot follow the host (%.0f s off)", d))
  end
end

function M:receive(f)
  if self.host or f[1] ~= "k" then return end
  self:syncClock(num(f[2] or ""))
  local list, seen = {}, {}
  for s in (f[3] or ""):gmatch("[^;]+") do
    local z = M.decode(s)
    if not z then return end -- a damaged list changes nothing
    if #list < MAX_ZONES and not seen[z.id] then
      seen[z.id] = true
      list[#list + 1] = z
    end
  end
  if self.fails >= MAX_FAILS then return end

  for _, z in ipairs(list) do
    local c = self.copies[z.id]
    if c and self.api.alive(c.h) then
      self.api.write(c.h, z)
    else
      local h = self.api.spawn(z)
      if h then
        self.copies[z.id] = { h = h }
        if not self.proven then
          self.proven = true
          self.api.log("weather: this PC now copies the host's weather zones")
        end
      else
        self.copies[z.id] = nil
        self.fails = self.fails + 1
        if self.fails >= MAX_FAILS then return self:giveUp("could not create a zone") end
      end
    end
  end
  for id, c in pairs(self.copies) do
    if not seen[id] then
      self.api.destroy(c.h)
      self.copies[id] = nil
    end
  end

  -- my own random zones go away, but only once copying is known to work (or the host has no zone at all)
  if self.proven or #list == 0 then
    local mine = {}
    for _, c in pairs(self.copies) do
      local a = self.api.addr(c.h)
      if a then mine[a] = true end
    end
    if not self.stopped then
      self.stopped = true
      self.api.stopSpawning()
    end
    for _, h in ipairs(self.api.zones() or {}) do
      local a = self.api.addr(h)
      if a and not mine[a] then
        self.api.destroy(h)
        self.removed = self.removed + 1
        if self.removed <= 5 then self.api.log("weather: a random zone of this PC removed, the host's are used") end
      end
    end
  end
end

-- the session ended: this PC makes its own weather again; the copies live out their time like any zone
function M:lost()
  self.copies = {}
  if self.stopped then
    self.stopped = false
    self.api.resumeSpawning()
  end
end

return M
