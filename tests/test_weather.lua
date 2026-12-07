-- Offline check of weather.lua: the friend's PC drops its own random weather zones and copies the host's.
-- Run with Lua 5.4:  lua tests/test_weather.lua mod/ue4ss/Mods/LastCaretakerCoop/Scripts/weather.lua
local Weather = dofile(arg[1])
local bad = 0
local function check(name, got, want)
  if got == want then print("ok   " .. name) else print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want)); bad = bad + 1 end
end
local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

local now = 0
local function zone(id, preset, x, rain)
  return { id = id, class = "/Game/Blueprints/Weather/WeatherVolumeActor.WeatherVolumeActor_C", preset = preset,
    curve = "/Game/Data/Curves/C_Weather.C_Weather", x = x, y = 0, z = 0, radius = 50000, height = 20000, range = 5000,
    priority = 2, multiplier = 0.8, mask = 7, time = 30, length = 600, scale = 1, dynamic = true,
    climate = { 24, 15, 12, rain, 0.9, 1, 0.2 }, wind = { 90, 60 } }
end
-- one fake PC: its zones are tables, keyed by themselves
local function pc(isHost, canSpawn)
  local w = { zones = {}, out = {}, clock = 1000, stopped = false, sticky = true, offset = 0, logs = {} }
  local api = {
    now = function() return now end, connected = function() return true end,
    log = function(s) w.logs[#w.logs + 1] = s end,
    send = function(...) w.out[#w.out + 1] = { ... } end,
    zones = function() local l = {} for h in pairs(w.zones) do l[#l + 1] = h end return l end,
    read = function(h) return h end,
    alive = function(h) return w.zones[h] == true end,
    addr = function(h) return h end,
    spawn = function(z)
      if not canSpawn then return nil end
      local h = {} for k, v in pairs(z) do h[k] = v end
      h.copy = true
      w.zones[h] = true
      return h
    end,
    write = function(h, z) h.x, h.time = z.x, z.time end,
    destroy = function(h) w.zones[h] = nil end,
    stopSpawning = function() w.stopped = true end, resumeSpawning = function() w.stopped = false end,
    clock = function() return w.clock + w.offset end,
    setClock = function(v) if w.sticky then w.clock = v - w.offset end end,
    shiftClock = function(d) w.offset = w.offset + d end,
  }
  w.m = Weather.new(api)
  w.m.host = isHost
  w.add = function(z) w.zones[z] = true return z end
  return w
end
local function step(h, c)
  now = now + 2
  h.m:tick()
  local q = h.out
  h.out = {}
  for _, f in ipairs(q) do c.m:receive(f) end
end

-- round trip of one zone
local z0 = zone("WeatherVolumeActor_C_2147482510", "/Game/Data/Weather/WP_Storm.WP_Storm", 123456, 0.75)
local back = Weather.decode(Weather.encode(z0))
check("zone survives the message: preset", back and back.preset, z0.preset)
check("zone survives the message: rain", back and back.climate[4], 0.75)
check("zone survives the message: position", back and back.x, 123456)
check("zone survives the message: wind", back and back.wind[2], 60)
check("a broken zone is refused", Weather.decode("x,y,z"), nil)
check("a zone with a strange class is refused", Weather.decode((Weather.encode(z0):gsub("/Game/", "C:/"))), nil)

-- host has a storm and rain; the friend has three zones of its own
local h, c = pc(true, true), pc(false, true)
local storm = h.add(zone("Z1", "/Game/Data/Weather/WP_Storm.WP_Storm", 1000, 0.9))
local rain = h.add(zone("Z2", "/Game/Data/Weather/WP_Rain.WP_Rain", 9000, 0.4))
for i = 1, 3 do c.add(zone("own" .. i, "/Game/Data/Weather/WP_Fog.WP_Fog", i, 0)) end
step(h, c)
local copies, own = 0, 0
for z in pairs(c.zones) do if z.copy then copies = copies + 1 else own = own + 1 end end
check("friend has a copy of both host zones", copies, 2)
check("friend's own random zones are gone", own, 0)
check("friend stopped making random weather", c.stopped, true)
local cs
for z in pairs(c.zones) do if z.id == "Z1" then cs = z end end
check("the copy is the storm", cs and cs.preset, storm.preset)
check("the copy has the host's rain", cs and cs.climate[4], 0.9)

-- the storm moves, the rain ends
storm.x, storm.time = 5000, 90
h.zones[rain] = nil
step(h, c)
check("the copy moved with the host's storm", cs.x, 5000)
check("the copy follows the storm's age", cs.time, 90)
check("the rain ended on the friend too", count(c.zones), 1)

-- nothing left on the host: nothing left on the friend
h.zones[storm] = nil
step(h, c)
check("no zones on the host, none on the friend", count(c.zones), 0)

-- the session ends: the friend makes its own weather again
c.m:lost()
check("random weather is back after the session", c.stopped, false)

-- a PC where zones cannot be created keeps its own weather
local h2, c2 = pc(true, true), pc(false, false)
h2.add(zone("Z1", "/Game/Data/Weather/WP_Storm.WP_Storm", 1000, 0.9))
for i = 1, 3 do c2.add(zone("own" .. i, "/Game/Data/Weather/WP_Fog.WP_Fog", i, 0)) end
for _ = 1, 8 do step(h2, c2) end
check("copies fail: the friend keeps its three zones", count(c2.zones), 3)
check("copies fail: random weather still on", c2.stopped, false)

-- a damaged list changes nothing
local h3, c3 = pc(true, true), pc(false, true)
c3.add(zone("own1", "/Game/Data/Weather/WP_Fog.WP_Fog", 1, 0))
c3.m:receive({ "k", "-", "garbage,in,the,list" })
check("damaged list: own zone kept", count(c3.zones), 1)

-- world clock: the friend is 100 s behind and the clock accepts a new value
h3.clock, c3.clock = 5000, 4900
step(h3, c3)
check("clock set to the host's", c3.clock, 5000)
-- world clock on a PC where the game puts the value back: the offset is moved instead
local h4, c4 = pc(true, true), pc(false, true)
h4.clock, c4.clock, c4.sticky = 5000, 4900, false
step(h4, c4); step(h4, c4)
check("clock follows through its offset", c4.clock + c4.offset, 5000)
-- a small difference is left alone
local h5, c5 = pc(true, true), pc(false, true)
h5.clock, c5.clock = 5000, 4990
step(h5, c5)
check("10 s of difference is left alone", c5.clock, 4990)

if bad > 0 then print("ERRORS " .. bad); os.exit(1) end
print("ALL OK")
