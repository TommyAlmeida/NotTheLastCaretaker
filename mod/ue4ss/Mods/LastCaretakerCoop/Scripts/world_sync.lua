-- The Last Caretaker Co-op - unofficial multiplayer mod, MIT license
-- Unreal adapter for sync_core and mobs. Everything runs on the game thread.
-- Rules learned the hard way: never call functions that output an FHitResult inside a tick (they leak Lua memory),
-- never use LoopAsync, and pass exactly the number of parameters of the UFunction.
local Core, Net, Mobs, Gear = require("sync_core"), require("network"), require("mobs"), require("gear")
local Rot = require("rot")
local Boxes, Boats, Tag = require("boxes"), require("boats"), require("nametag")
local Power = require("power")
local mobs, boxes, boats, power
local lamps, lampLog = 0, 0
local W = {}
local SPAWN_RADIUS, NEW_RADIUS, WARMUP, RF_WAS_LOADED = 8000, 900, 10, 0x80000
local core, world, pawn, subsystem, since = nil, nil, nil, nil, nil
local byAddr, class, queue, scanned, scanned2 = {}, {}, {}, false, false

local function log(s) print("[Coop] " .. s .. "\n") end
local function ok(o) return o ~= nil and o:IsValid() end
local errAt = {}
local function try(f, ...)
  local good, a, b = pcall(f, ...)
  if good then return a, b end
  local e, now = tostring(a), os.clock()
  if not errAt[e] or now - errAt[e] > 30 then
    errAt[e] = now
    log("error: " .. e)
  end
end
local function path(o) return (o:GetFullName():gsub("^%S+%s+", "")) end
local function dying(a)
  local good, r = pcall(function() return a:IsActorBeingDestroyed() end)
  if not good then return true end
  return r
end

local function asset(p)
  local o = StaticFindObject(p)
  if not ok(o) then
    LoadAsset(p)
    o = StaticFindObject(p)
  end
  if ok(o) then return o end
end

local KINDS = {
  item = "/Script/Voyage.VoyageDynamicMeshActor",
  door = "/Script/Voyage.VoyageDoorActor",
  switch = "/Script/Voyage.VoyageModuleGenericSwitchActor",
  cable = "/Script/Voyage.ModulesConnectCable",
  egg = "/Script/Voyage.VoyageEggSackActor",
  npc = "/Script/Voyage.VoyageNPCBaseCharacter",
  boat = "/Script/Voyage.VoyageBoatPawn",
  lamp = "/Game/Blueprints/Props/Lights/BP_LightBase.BP_LightBase_C",
  ladder = "/Game/Blueprints/Props/BP_Ladder_Extendable.BP_Ladder_Extendable_C"
}
local moduleClass, sockClass
local function kindOf(a)
  local key = a:GetClass():GetAddress()
  local k = class[key]
  if k == nil then
    k = { none = true }
    for name, p in pairs(KINDS) do
      local s = StaticFindObject(p)
      if ok(s) and a:IsA(s) then
        k = { [name] = true }
        break
      end
    end
    moduleClass = moduleClass or StaticFindObject("/Script/Voyage.VoyageModuleComponent")
    sockClass = sockClass or StaticFindObject("/Script/Voyage.ModuleSocketComponent")

    local char = StaticFindObject("/Script/Voyage.VoyageBaseCharacter")
    if not k.npc and ok(char) and a:IsA(char) then
      class[key] = { none = true }
      return class[key]
    end
    if not k.item and not k.npc and not k.egg and not k.boat and not k.cable and not k.lamp then
      local base, inv = StaticFindObject("/Game/Blueprints/Interactives/Containers/BP_Container_Base.BP_Container_Base_C"), StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent")
      local n = a:GetClass():GetFName():ToString()
      if ((ok(base) and a:IsA(base)) or n:find("^BP_Inventory_Container") or n:find("^BP_Inventory_PlayerBox")) and ok(inv) and ok(a:GetComponentByClass(inv)) then
        k.box = true
        k.none = nil
      end
    end
    if not k.item and not k.npc and not k.egg and not k.boat and not k.lamp and ok(moduleClass) and ok(a:GetComponentByClass(moduleClass)) then
      k.module = true
      k.none = nil
    end

    if k.none and ok(sockClass) and ok(a:GetComponentByClass(sockClass)) then
      k.sock = true
      k.none = nil
    end
    class[key] = k
  end
  return k
end

local function pidOf(a, item)
  local comp
  if item then comp = a.VoyagePersistentActor else comp = a.PersistentComponent end
  if item == "egg" then comp = a.Persistent end
  if type(comp) ~= "userdata" or not comp:IsValid() then return end
  local id = comp.PersistentUniqueIdRuntime
  if type(id) == "number" and id ~= 0 then return string.format("%d", id) end
end

local function onBoard(a)
  local n = a:GetFName():ToString()
  if n:find("^BP_Boat_[%w_]-LevelInstance") then return n end
end
local modKey = {}
local function stateKey(a)
  local mk = modKey[a:GetAddress()]
  if mk then return mk end
  local b = onBoard(a)
  if b then return b end
  local p = pidOf(a, false)
  if p then
    if not core:trusted(p) then return end
    return p .. ":" .. a:GetClass():GetFName():ToString()
  end
  local n = path(a)
  if n:find("_UAID_", 1, true) then return n end
end

local function idOf(a)
  local cls = StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent")
  local comp = ok(cls) and a:GetComponentByClass(cls)
  if not ok(comp) then return end
  local id = comp.PersistentUniqueIdRuntime
  if type(id) == "number" and id ~= 0 then return string.format("%d", id) end
end
local function boxKey(a)
  local mk = modKey[a:GetAddress()]
  if mk then return mk end
  local p = idOf(a)
  if p and core:trusted(p) then return p .. ":" .. a:GetClass():GetFName():ToString() end
  local n = path(a)
  if n:find("_UAID_", 1, true) then return n end
end
local helms = {}
local sockKey, held = {}, {}
local cables, NAME_NONE = {}, nil
local allCables = {}
local function none()
  NAME_NONE = NAME_NONE or FName("None")
  return NAME_NONE
end
local function label(a)
  local i = a.CurrentVisualizeItem
  if type(i) == "userdata" and i:IsValid() then return path(i) end
end
local function pose(a)
  local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
  local function n(v) return string.format("%.2f", v) end
  return { x = n(l.X), y = n(l.Y), z = n(l.Z), p = n(Rot.p(r)), w = n(Rot.w(r)), r = n(Rot.r(r)) }
end
local function dist(x, y, z)
  local p = pawn:K2_GetActorLocation()
  return math.sqrt((p.X - x) ^ 2 + (p.Y - y) ^ 2 + (p.Z - z) ^ 2)
end

local function attachedToBoat(a)
  local cls = StaticFindObject("/Script/Voyage.VoyageBoatPawn")
  for _ = 1, 8 do
    if not ok(a) then return false end
    if ok(cls) and a:IsA(cls) then return true end
    local up = a:GetAttachParentActor()
    if not ok(up) then up = a:GetParentActor() end
    a = up
  end
  return false
end
local function sockets(a, key, reg)
  if not ok(sockClass) then return end
  local list = a:K2_GetComponentsByClass(sockClass)
  local function each(s)
    if type(s) == "userdata" and s:type() == "RemoteUnrealParam" then s = s:get() end

    local real = ok(s) and (not s.bIsVirtual or s:GetClass():GetFName():ToString():find("SocketView", 1, true) ~= nil)
    if real then
      local sk = key .. "/" .. s:GetFName():ToString()
      local sa = s:GetAddress()
      sockKey[sa] = sk
      reg.socks = reg.socks or {}
      reg.socks[#reg.socks + 1] = { sk, sa }
      core:sockAdd(sk, s)
    end
  end
  if type(list) == "table" then for _, s in pairs(list) do each(s) end
  else list:ForEach(function(_, s) each(s) end) end
end

local function boatBody(a)
  if not ok(a) or dying(a) then return end
  local root = a:K2_GetRootComponent()
  if ok(root) and root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) then return root end
end
local function boatScore(a)
  if not boatBody(a) then return 0 end
  return path(a):find("_UAID_", 1, true) and 1 or 2
end
local burstWatch, burstLog = nil, 0
local function watchBirth(a)
  if not burstWatch or os.clock() > burstWatch.t or burstLog >= 40 or not ok(a) then return end
  local l = a:K2_GetActorLocation()
  local p = burstWatch.p
  if (l.X - p.x) ^ 2 + (l.Y - p.y) ^ 2 + (l.Z - p.z) ^ 2 > 2500 * 2500 then return end
  burstLog = burstLog + 1
  log("born near the burst sack: " .. a:GetClass():GetFName():ToString())
end
local machineLog, machineSkip = 0, {}
local function machineInventories(a, reg)
  local invC = StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent")
  if not ok(invC) or onBoard(a) then return end
  local list = a:K2_GetComponentsByClass(invC)
  if not list or #list == 0 then return end
  local n = a:GetClass():GetFName():ToString()
  local fab = StaticFindObject("/Script/Voyage.VoyageFabricatorComponent")
  local isMachine = (ok(fab) and ok(a:GetComponentByClass(fab))) or n:find("Recycl") or n:find("Shred") or n:find("Grind") or n:find("Crush") or n:find("Fabric") or n:find("Craft")
  if not isMachine then
    if not machineSkip[n] then
      machineSkip[n] = true
      log("module with inventory not shared: " .. n)
    end
    return
  end
  local bk = boxKey(a)
  if not bk then return end
  reg.machine = {}
  for i = 1, #list do
    local inv = list[i]
    if type(inv) == "userdata" and inv.get and not pcall(function() return inv:IsValid() end) then inv = inv:get() end
    if pcall(function() return inv:IsValid() end) and ok(inv) then
      local key = bk .. "#inv" .. i
      reg.machine[#reg.machine + 1] = key
      boxes:add(key, { a = a, inv = inv })
    end
  end
  byAddr[a:GetAddress()] = reg
  if machineLog < 20 then
    machineLog = machineLog + 1
    log("machine inventories shared: " .. n .. " x" .. #list)
  end
end

local function register(a, isNew)
  if not ok(a) or dying(a) then return true end
  if isNew then try(watchBirth, a) end
  local k = kindOf(a)
  if k.none then return true end
  local addr = a:GetAddress()
  local reg = byAddr[addr] or { keys = {} }
  if k.item then
    local pid = pidOf(a, true)
    if not pid then return false end
    if not scanned2 then core:note(pid) end
    reg.pid = pid
    byAddr[addr] = reg
    local l = a:K2_GetActorLocation()
    core:itemBegin(pid, a, isNew and dist(l.X, l.Y, l.Z) < NEW_RADIUS)
    return true
  end
  if k.cable then
    reg.cable = true
    byAddr[addr] = reg
    allCables[addr] = a
    return true
  end
  if k.egg then
    local p = pidOf(a, "egg")
    local n = path(a)
    local ek = p and core:trusted(p) and p or (n:find("_UAID_", 1, true) and n)
    if ek then
      reg.egg = ek .. ":" .. a:GetClass():GetFName():ToString()
      byAddr[addr] = reg
      mobs:eggAdd(reg.egg, a)
    end
    return true
  end
  if k.boat then
    local bk = a:GetClass():GetFName():ToString()
    local old = boats.boats[bk]
    local better = boatScore(a)
    if better == 0 then return false end
    if old and ok(old.h) and old.h:GetAddress() ~= addr and boatScore(old.h) >= better then
      log("barca doppia ignorata: " .. path(a))
      return true
    end
    if old and ok(old.h) then byAddr[old.h:GetAddress()] = nil end
    reg.boat = bk
    byAddr[addr] = reg
    boats:add(reg.boat, a)
    W.newBoat()
    reg.keys[1] = reg.boat .. "#anchor"
    core:stateAdd(reg.keys[1], { a = a, t = "anchor" })
    local m = a:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageModuleComponent"))
    if ok(m) then
      reg.keys[2] = reg.boat .. "#mod"
      core:stateAdd(reg.keys[2], { a = a, t = "mod", m = m })
      reg.power = reg.boat
      power:add(reg.boat, m)
    end
    local pc = a:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyagePaintInventoryComponent"))
    if ok(pc) then
      reg.box = reg.boat .. "#paint"
      boxes:add(reg.box, { a = a, inv = pc, paint = true })
      log("boat paint shared: " .. reg.box)
    end
    log("boat: " .. reg.boat)
    return true
  end
  if k.lamp then
    local lk = onBoard(a)
    if lk then
      byAddr[addr] = reg
      reg.keys[1] = lk .. "#lamp"
      core:stateAdd(reg.keys[1], { a = a, t = "lamp", hold = true })
      lamps = lamps + 1
    end
    return true
  end
  if k.ladder then
    local lk = onBoard(a) or boxKey(a)
    if lk then
      byAddr[addr] = reg
      reg.keys[1] = lk .. "#ladder"
      core:stateAdd(reg.keys[1], { a = a, t = "ladder", up = true })
    end
    return true
  end

  if (k.module or k.box) and not k.switch and not k.door and isNew and not modKey[addr] and not onBoard(a) then
    local id = idOf(a)
    local root = a:K2_GetRootComponent()
    local l = a:K2_GetActorLocation()
    if id and (not core:trusted(id) or not core.seen[id]) and scanned2 and ok(root) and dist(l.X, l.Y, l.Z) < NEW_RADIUS then
      -- A loose object the player put down, or something built in place (cable extender, solar panel): the second
      -- kind has no physics. Only ids made during this session count for it, so nothing loaded from the save does.
      local loose = root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) and root:IsSimulatingPhysics(none())
      if loose or not core:trusted(id) then
        modKey[addr] = "new" .. core.tag .. id .. ":" .. a:GetClass():GetFName():ToString()
        core:modNew(modKey[addr], not loose)
        if not loose then log("built in place, shared once it stays put: " .. a:GetClass():GetFName():ToString()) end
      end
    end
  end
  if k.box then
    local bk = boxKey(a)
    if bk then
      reg.box = bk
      byAddr[addr] = reg
      if not k.module then
        reg.mover = bk
        core:moverAdd(bk, a)
      end
      boxes:add(bk, { a = a, inv = a:GetComponentByClass(StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent")) })
    end
    if not k.module then return true end
  end

  if k.module and not k.box and not reg.machine then try(machineInventories, a, reg) end
  if k.sock then
    local sk = onBoard(a) or boxKey(a)

    if not sk and (path(a):find("/Maps/Boats/", 1, true) or attachedToBoat(a)) then sk = "boat/" .. a:GetFName():ToString() end
    if not sk then
      local l = a:K2_GetActorLocation()
      sk = string.format("loc/%s/%.0f,%.0f,%.0f", a:GetClass():GetFName():ToString(), l.X / 10, l.Y / 10, l.Z / 10)
    end
    if sk then
      byAddr[addr] = reg
      sockets(a, sk, reg)
    end
    return true
  end
  if a:GetClass():GetFName():ToString() == "BP_Steering_C" then helms[addr] = { a = a } end
  local key = stateKey(a)
  if not key then
    if k.npc then
      reg.loose = true
      byAddr[addr] = reg
      mobs:npcLoose(a)
    end
    -- A module made during the session that did not count as "put down by this player" at the first look (the game
    -- can turn its physics on a moment after creating it). Unshared, its sockets are unknown to the other PC and
    -- no cable to it can be shared. Look again for a couple of seconds, and say once why it did not count.
    if (k.module or k.box) and isNew and scanned2 and not onBoard(a) then
      local id = idOf(a)
      if id and not core:trusted(id) then
        W.newWait = W.newWait or { n = 0 }
        if not W.newWait[addr] and W.newWait.n < 30 then
          W.newWait[addr], W.newWait.n = true, W.newWait.n + 1
          local root, l = a:K2_GetRootComponent(), a:K2_GetActorLocation()
          local phys = ok(root) and root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) and root:IsSimulatingPhysics(none())
          log(string.format("new object not shared yet: %s, physics %s, %.0f cm from me", a:GetClass():GetFName():ToString(), tostring(phys), dist(l.X, l.Y, l.Z)))
        end
        return false
      end
    end
    return true
  end
  byAddr[addr] = reg
  if k.npc then
    reg.npc = key
    mobs:npcAdd(key, a)
    return true
  end
  local function add(suffix, h)
    reg.keys[#reg.keys + 1] = key .. suffix
    core:stateAdd(key .. suffix, h)
  end
  if k.door then
    local h = { a = a, t = "door", key = key .. "#door" }
    add("#door", h)
    reg.door = h.key
    core:doorAdd(h.key, h)
  end
  if k.switch then
    if a.SwitchType == 0 then
      add("#switch", { a = a, t = "switch" })
    else
      reg.lever = key .. "#lever"
      core:leverAdd(reg.lever, a)
    end
  end
  if k.module then
    sockets(a, key, reg)
  end
  if k.module and not k.switch then
    local m = a:GetComponentByClass(moduleClass)

    local pc = StaticFindObject("/Game/Blueprints/Modules/Utility/MovingPlatform.MovingPlatform_C")
    if ok(pc) and a:IsA(pc) then
      reg.plat = key .. "#plat"
      core:platAdd(reg.plat, a)
      m = nil
    end
    if ok(m) then
      add("#mod", { a = a, t = "mod", m = m })
      add("#fix", { a = a, t = "fix", m = m })
      reg.power = key
      power:add(key, m)
      if not k.door then
        if core:modBegin(key, a) then return true end
        reg.mover = key
        core:moverAdd(key, a)
      end
    end
  end
  return true
end

local api = { log = log, now = os.clock, send = function(l) Net.send(l) end }

function api.destroy(a)
  try(function()

    if ok(a) and ok(subsystem) and not dying(a) then subsystem:DestroyActor(a, 0.0) end
  end)
end

function api.get(h)
  return (try(function()
    if not ok(h.a) then return nil end
    if h.t == "door" then
      local d = h.a.DoorStateDesired
      if d == 1 or d == 2 then return 1 elseif d == 0 or d == 3 then return 0 end
      return nil
    end
    if h.t == "switch" then return h.a:IsOn() and 1 or 0 end
    if h.t == "fix" then return ok(h.m) and (h.m:IsBroken() and 0 or 1) or nil end
    if h.t == "lamp" then return (h.a.IsOn and 1 or 0) + (h.a.HasPower and 2 or 0) end
    if h.t == "anchor" then return h.a.AnchorsDropped and 1 or 0 end
    if h.t == "ladder" then return (h.a.IsExtended or h.a.IsExtending) and 1 or 0 end
    if ok(h.m) then return h.m.DesiredModuleState end
  end))
end

function api.set(h, v)
  try(function()
    if not ok(h.a) or dying(h.a) then return end
    if h.t == "door" then
      if core:recentPos(h.key) then return end
      h.a:SetDoorState(v == 1 and 2 or 0)

      local m = h.a.ModuleComponent
      if not (ok(m) and m:HasPower()) then h.a:SetDoorPosition(v == 1 and 1.0 or 0.0, true) end
    elseif h.t == "fix" then
      if not ok(h.m) then return end
      local max = h.m:GetMaxDurability()
      local before = h.m:GetDurability()
      if v == 1 then
        h.m:Repair(max)
        if h.m:IsBroken() then
          local ctl = ok(pawn) and pawn:GetController()
          try(function() h.a:RepairEntity(ok(ctl) and ctl or nil, 1.0) end)
        end
        if h.m:IsBroken() then
          local d = h.m.DestructibleObjectReference
          if ok(d) then d:OverrideHealth(max) end
        end
      elseif v == 0 then
        h.m:Break(max)
      end
      log(string.format("%s by the other player: %s, durability %.1f -> %.1f of %.1f, broken %s", v == 1 and "repaired" or "broken", h.a:GetFName():ToString(), before, h.m:GetDurability(), max, tostring(h.m:IsBroken())))
    elseif h.t == "lamp" then
      if v < 0 or v > 3 then return end
      if lampLog < 12 then
        lampLog = lampLog + 1
        log("light on board by the other player: " .. h.a:GetFName():ToString() .. " = " .. string.format("%d", v))
      end
      h.a.HasPower = v >= 2
      if v % 2 == 1 then h.a:TurnLightOn() else h.a:TurnLightOff() end
    elseif h.t == "ladder" then

      if v == 1 and not h.a.IsExtended and not h.a.IsExtending then
        h.a:Extend()
        log("ladder opened by the other player: " .. h.a:GetFName():ToString())
      end
    elseif h.t == "anchor" then
      if v == 1 then h.a:DropAnchors() else h.a:LiftAnchors() end
    elseif h.t == "switch" then

      if h.a.SwitchType == 0 then
        if v == 1 then h.a:TurnON() else h.a:TurnOFF() end
      end
    elseif v >= 0 and v <= 2 and ok(h.m) then
      h.m:SetDesiredModuleState(v)
    end
  end)
end

local deckKey, deckSeen, baseCache = nil, 0, {}
local function boatPose(key)
  local b = boats and boats.boats[key]
  if not b or not boatBody(b.h) then return end
  local l, r = b.h:K2_GetActorLocation(), b.h:K2_GetActorRotation()
  return { x = l.X, y = l.Y, z = l.Z, p = Rot.p(r), w = Rot.w(r), r = Rot.r(r), a = b.h }
end
W.newBoat = function() baseCache = {} end
W.boatPose = function(key) return (try(boatPose, key)) end
W.deck = Boats
W.boatVelocity = function(a)
  return (try(function()
    local root = boatBody(a)
    if not root then return end
    local v = root:GetPhysicsLinearVelocity(none())
    return { X = v.X, Y = v.Y }
  end))
end
local boatOf
W.boatOf = function(c) return boatOf(c) end
boatOf = function(comp)
  local addr = comp:GetAddress()
  local c = baseCache[addr]
  if c ~= nil then return c end
  local a = comp:GetOwner()
  for _ = 1, 8 do
    if not ok(a) then break end
    local reg = byAddr[a:GetAddress()]
    if reg and reg.boat then
      baseCache[addr] = reg.boat
      return reg.boat
    end
    local up = a:GetAttachParentActor()
    if not ok(up) then up = a:GetParentActor() end
    a = up
  end
  baseCache[addr] = false
  return false
end

-- the boat an object is on: the one it is attached to, else one it is within reach of (same reach as for the player)
function W.boatUnder(a)
  if not boats then return end
  local reg = byAddr[a:GetAddress()]
  if reg and reg.boat then return end -- a boat is not on itself
  local root = a.RootComponent
  local k = ok(root) and boatOf(root) or nil
  if k then return k end
  local l = a:K2_GetActorLocation()
  for key in pairs(boats.boats) do
    local t = boatPose(key)
    if t and math.abs(t.x - l.X) < 3500 and math.abs(t.y - l.Y) < 3500 and math.abs(t.z - l.Z) < 2500 then return key end
  end
end

function W.deckOf(p, vehicle, now)
  return (try(function()
    if not boats then return end
    if ok(vehicle) then
      local reg = byAddr[vehicle:GetAddress()]
      deckKey, deckSeen = reg and reg.boat or nil, now
      return deckKey
    end
    local base = p.BasedMovement.MovementBase
    if ok(base) then
      local k = boatOf(base) or nil
      if not k and base.Mobility == 2 then

        local owner = base:GetOwner()
        local reg = ok(owner) and byAddr[owner:GetAddress()]
        if not reg or not (reg.plat or reg.pid) then
          local l = p:K2_GetActorLocation()
          for key in pairs(boats.boats) do
            local t = boatPose(key)
            if t and math.abs(t.x - l.X) < 3500 and math.abs(t.y - l.Y) < 3500 and math.abs(t.z - l.Z) < 2500 then k = key end
          end
        end
      end
      if k ~= deckKey then log("deck: " .. tostring(k) .. " from " .. base:GetFullName()) end
      deckKey, deckSeen = k, now
    elseif now - deckSeen > 1.5 or not p.CharacterMovement:IsFalling() then
      deckKey = nil
    end
    return deckKey
  end))
end
local driving
local ba = { now = os.clock }
function ba.send(...) if core and core.connected then Net.send(table.concat({ ... }, "\t")) end end
function ba.state(a)
  return (try(function()
    local root = boatBody(a)
    if not root then return end
    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
    local v, t = root:GetPhysicsLinearVelocity(none()), root:GetPhysicsAngularVelocityInDegrees(none())
    return { x = l.X, y = l.Y, z = l.Z, w = Rot.w(r), vx = v.X, vy = v.Y, turn = t.Z, driven = ok(driving) and driving:GetAddress() == a:GetAddress() }
  end))
end
function ba.steer(a, vx, vy, turn)
  try(function()
    local root = boatBody(a)
    if not root then return end
    local v, t = root:GetPhysicsLinearVelocity(none()), root:GetPhysicsAngularVelocityInDegrees(none())
    root:SetPhysicsLinearVelocity({ X = vx, Y = vy, Z = v.Z }, false, none())
    root:SetPhysicsAngularVelocityInDegrees({ X = t.X, Y = t.Y, Z = turn }, false, none())
  end)
end
function ba.jump(a, x, y, z, yaw)
  try(function()
    local key = a:GetClass():GetFName():ToString()
    local before = deckKey == key and boatPose(key) or nil
    local p = before and pawn:K2_GetActorLocation() or nil
    local px, py, pz
    if p then px, py, pz = Boats.toDeck(before, p.X, p.Y, p.Z, 0) end
    local r = a:K2_GetActorRotation()
    a:K2_TeleportTo({ X = x, Y = y, Z = z }, Rot.make(Rot.p(r), yaw, Rot.r(r)))
    log(string.format("boat moved by the other player to %.0f %.0f", x, y))
    local after = before and boatPose(key)
    if after then
      local wx, wy, wz = Boats.toWorld(after, px, py, pz, 0)
      local pr = pawn:K2_GetActorRotation()
      pawn:K2_TeleportTo({ X = wx, Y = wy, Z = wz + 10 }, Rot.make(Rot.p(pr), Rot.w(pr), Rot.r(pr)))
    end
  end)
end

function ba.lock(key, boat, busy)
  try(function()
    for addr, e in pairs(helms) do
      if not ok(e.a) or dying(e.a) then helms[addr] = nil
      else
        local root = e.a:K2_GetRootComponent()
        local mine = ok(root) and boatOf(root) or nil
        if not mine then
          local n = onBoard(e.a)
          if n and n:sub(1, #key) == key then mine = key end
        end
        if mine == key then
          if busy and not e.off and e.a:GetActorEnableCollision() then
            e.off = true
            e.a:SetActorEnableCollision(false)
            log("helm taken by the other player")
          elseif not busy and e.off then
            e.off = nil
            e.a:SetActorEnableCollision(true)
            log("helm free")
          end
        end
      end
    end
  end)
end
function ba.eject(a)
  try(function()
    local ctl = W.controller
    if not ok(ctl) or not ok(ctl.Pawn) or ctl.Pawn:GetAddress() ~= a:GetAddress() then return end
    local d = a.Driver
    local to = ok(d) and d or pawn
    if not ok(to) then return end
    log("helm already taken: leaving it")
    ctl:Possess(to)
  end)
end

local pa = { send = ba.send }
local POWER_TYPES, capacity = { 0, 1, 2, 3, 4, 10, 11, 12, 16, 17 }, {}
local powerLog = 0
function pa.amounts(m)
  return (try(function()
    if not ok(m) then return end

    local addr, now = m:GetAddress(), os.clock()
    local e = capacity[addr]
    if not e or now > e.t then
      e = { t = now + 20 + (addr % 10) }
      for _, t in ipairs(POWER_TYPES) do
        local max = m:GetMaxResourceAmount(t)
        if max > 0 then e[#e + 1] = { t, max } end
      end
      capacity[addr] = e
    end
    local out = {}
    for _, q in ipairs(e) do out[q[1]] = { n = m:GetResourceAmount(q[1]), max = q[2] } end
    return out
  end))
end
function pa.set(m, t, diff)
  try(function()
    if not ok(m) then return end
    if diff > 0 then m:ForceAddResource(t, diff) else m:RemoveResource(t, -diff, 2) end
    if powerLog < 25 then
      powerLog = powerLog + 1
      log(string.format("resource aligned with the host: %s type %d, %+.1f -> %.1f", m:GetOwner():GetFName():ToString(), t, diff, m:GetResourceAmount(t)))
    end
  end)
end

local xa = { now = os.clock, log = function(s) log(s) end, send = ba.send }
function xa.distance(h)
  return (try(function()
    if not ok(h.a) or dying(h.a) or not ok(pawn) then return end
    local l = h.a:K2_GetActorLocation()
    return dist(l.X, l.Y, l.Z)
  end))
end
function xa.quick(h)
  return (try(function()
    if not ok(h.inv) then return end
    return h.inv:GetTotalNumItems() .. "/" .. h.inv:GetNumOccupiedSlots()
  end))
end
local itemPath = {}
local function learn(inv)
  local function each(e)
    if type(e) == "userdata" and e:type() == "RemoteUnrealParam" then e = e:get() end
    if ok(e) then itemPath[e:GetFName():ToString()] = path(e) end
  end
  local all = inv:GetAllItems()
  if type(all) == "table" then
    for _, e in pairs(all) do each(e) end
  else
    all:ForEach(function(_, e) each(e) end)
  end
end
function xa.read(h)
  return (try(function()
    local inv = h.inv
    if not ok(inv) or not ok(h.a) or dying(h.a) then return end
    local out, miss = {}, false
    local function pass()
      out, miss = {}, false
      inv.Items:ForEach(function(k, v)
        local s = v:get()
        local d = s.Data
        local n = d.ItemCount
        if n > 0 then
          local name = s.AssetName:ToString()
          local p = itemPath[name]
          if not p then miss = true end
          local hex, size = "", #d.ItemData
          if size > 0 and size <= 4096 then
            local b = {}
            for i = 1, size do b[i] = string.format("%02x", d.ItemData[i] & 255) end
            hex = table.concat(b)
          end
          out[k:get()] = { path = p or "", n = n, flags = d.Flags & 255, hex = hex }
        end
      end)
    end
    pass()
    if miss then
      learn(inv)
      pass()
    end
    if miss then return end
    return out
  end))
end
local boxLog = 0
function xa.write(h, want)
  try(function()
    local inv = h.inv
    local have = xa.read(h)
    if not have then return end
    if h.a.InitialLootSpawned == false then h.a.InitialLootSpawned = true end
    local function same(a, b) return a and b and a.path == b.path and a.n == b.n and a.hex == b.hex end
    local removed, added, failed = 0, 0, 0
    for slot, e in pairs(have) do
      if not same(e, want[slot]) then
        inv:RemoveSlot(slot, e.n, true)
        removed = removed + 1
      end
    end
    for slot, e in pairs(want) do
      if not same(e, have[slot]) then
        local item = asset(e.path)
        if item and inv:AddToSlot(item, slot, { ItemCount = e.n, Flags = e.flags }, true) == e.n then
          added = added + 1
          if #e.hex > 0 then
            inv.Items:ForEach(function(k, v)
              if k:get() ~= slot then return end
              local d = v:get().Data.ItemData
              for i = 1, #e.hex // 2 do d[i] = tonumber(e.hex:sub(i * 2 - 1, i * 2), 16) end
            end)
          end
        else
          failed = failed + 1
        end
      end
    end
    if boxLog < 20 or failed > 0 then
      boxLog = boxLog + 1
      log(string.format("container updated by the other player: %s, removed %d, added %d, failed %d", h.a:GetFName():ToString(), removed, added, failed))
    end
  end)
end

function api.world(r)
  return (try(function()
    local t = boatPose(r.f)
    if not t then return end
    local x, y, z, yaw = Boats.toWorld(t, r.x, r.y, r.z, r.w)
    return { x = x, y = y, z = z, p = r.p, w = yaw, r = r.r, f = r.f, deck = { r.x, r.y, r.z, r.w } }
  end))
end
function api.pose(a)
  return (try(function()
    if not ok(a) then return end
    local r = pose(a)
    -- The boat the OBJECT is on decides, not the one the player stands on: a thing built on the boat while the
    -- player was on the pier, in the air or standing on a crate went out in world coordinates, and on the other PC
    -- it stayed behind, floating, when the boat moved.
    local key = W.boatUnder(a)
    if not key and deckKey and ok(pawn) then
      local l, p = a:K2_GetActorLocation(), pawn:K2_GetActorLocation()
      if (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2 < 1500 * 1500 then key = deckKey end
    end
    local t = key and boatPose(key)
    if t then
      local x, y, z, yaw = Boats.toDeck(t, tonumber(r.x), tonumber(r.y), tonumber(r.z), tonumber(r.w))
      r.x, r.y, r.z, r.w, r.f = string.format("%.2f", x), string.format("%.2f", y), string.format("%.2f", z), string.format("%.2f", yaw), key
    end
    return r
  end))
end

function api.describe(a)
  return (try(function()
    if not ok(a) then return end
    local inv = a.InternalInventory
    if not ok(inv) then return end
    local out, seen = {}, {}
    local function each(e)
      if type(e) == "userdata" and e:type() == "RemoteUnrealParam" then e = e:get() end
      if ok(e) then
        local p = path(e)
        if not seen[p] then
          seen[p] = true
          out[#out + 1] = p .. "=" .. string.format("%d", inv:GetNumItems(e))
        end
      end
    end
    local all = inv:GetAllItems()
    if type(all) == "table" then
      for _, e in pairs(all) do each(e) end
    else
      all:ForEach(function(_, e) each(e) end)
    end
    if #out == 0 then return end
    local r = pose(a)
    r.class = path(a:GetClass())
    r.items = table.concat(out, ";")
    return r
  end))
end

function api.label(a) return (try(function() if ok(a) then return label(a) end end)) end

local unknownSock = {}

function api.peer(s)
  return (try(function()
    if not ok(s) then return nil end
    local o = s:GetConnectedSocket()
    if not ok(o) then return "-" end
    local k = sockKey[o:GetAddress()]
    if k then return k end
    local owner = o:GetOwner()
    if ok(owner) and ok(pawn) and owner:GetAddress() == pawn:GetAddress() then return "@" end
    local oa = o:GetAddress()
    if not unknownSock[oa] then
      unknownSock[oa] = true
      log("socket not shared: " .. o:GetFullName())
    end
  end))
end

function api.hasCable(s)
  return (try(function()
    if not ok(s) then return nil end
    return s:IsSocketConnectedOrHasCable() and true or false
  end))
end
local cableClass
local function isCable(a)
  cableClass = cableClass or StaticFindObject("/Script/Voyage.ModulesConnectCable")
  return ok(a) and ok(cableClass) and a:IsA(cableClass)
end

local function heldCable(p)
  local comp = p:GetGrabbedObject()
  if not ok(comp) then return end
  local a = comp:GetOwner()
  if not isCable(a) then return end
  local sa, sb = a.SphereA, a.SphereB
  if ok(sa) and sa:GetAddress() == comp:GetAddress() then return a, sa, sb end
  return a, sb, sa
end
local function socketOf(sphere)
  local c = sphere
  for _ = 1, 6 do
    if not ok(c) then return end
    local k = sockKey[c:GetAddress()]
    if k then return k, c end
    c = c:GetAttachParent()
  end
end
function api.hand()
  return try(function()
    if not ok(pawn) then return end
    local a, _, other = heldCable(pawn)
    if not a then return end
    local k = socketOf(other)
    if not k then return end
    local it = a.CableItem
    return k, ok(it) and path(it) or ""
  end)
end
local function avatar()
  local a = W.avatar and W.avatar()
  if ok(a) and not dying(a) and not (ok(pawn) and a:GetAddress() == pawn:GetAddress()) then return a end
end
local RESULT = { [0] = "ok", "not a character", "no cable", "cable not found", "socket in use", "one end connected",
  "wrong cable", "invalid operation", "switch cable", "reel in" }
local function plug(s, p)
  local r = s:ConnectCableToSocket(p)
  log("ConnectCableToSocket = " .. tostring(r) .. " " .. tostring(RESULT[r] or ""))
  return r
end
local inHand

local thaw local known = {}
local function remember(s, c) if ok(s) and c then known[s:GetAddress()] = c end end
local function touches(c, me)
  for _, sp in ipairs({ c.SphereA, c.SphereB }) do
    local _, at = socketOf(sp)
    if at and at:GetAddress() == me then return true end
  end
  return false
end
local function cableLib() return StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary") end
local function cableOf(s)
  if not ok(s) then return end
  local good, nc = pcall(function() return cableLib():GetCableFromSocket(s) end)
  if good and type(nc) == "userdata" and nc:IsValid() and not dying(nc) then return nc end
  local me = s:GetAddress()
  if inHand and ok(inHand.c) and inHand.s:GetAddress() == me then return inHand.c end
  for addr, c in pairs(allCables) do
    if not ok(c) or dying(c) then allCables[addr] = nil
    elseif touches(c, me) then return c end
  end
  local c = known[me]
  if c and ok(c) and not dying(c) and (ok(s:GetConnectedSocket()) or s:IsSocketConnectedOrHasCable()) then return c end
  known[me] = nil
end

local function cableAt(s)
  local c = cableOf(s)
  if not c then return end
  local me = s:GetAddress()
  local function plugged(sp)
    local at = sp:GetAttachParent()
    return ok(at) and at:GetAddress() == me
  end
  if plugged(c.SphereA) then return c, c.SphereB end
  if plugged(c.SphereB) then return c, c.SphereA end

  local l = s:K2_GetComponentLocation()
  local function d2(sp)
    local q = sp:K2_GetComponentLocation()
    return (q.X - l.X) ^ 2 + (q.Y - l.Y) ^ 2 + (q.Z - l.Z) ^ 2
  end
  if d2(c.SphereA) > d2(c.SphereB) then return c, c.SphereA end
  return c, c.SphereB
end

local function quiet(cc) if cc.bEnableCableToCableCollision then cc.bEnableCableToCableCollision = false end end
local function resize(c, n, side)
  if n <= 0 then return end
  quiet(c.Cable)
  local k = #c.Cable.Particles
  if k < 2 then return end
  if c.Cable.NumSegments ~= k - 1 then c.Cable.NumSegments = k - 1 end
  c:AddSegments(side, n)
end
local function pin(c, sp, on)
  local first = c.SphereA:GetAddress() == sp:GetAddress()
  local cc = c.Cable
  if first then cc.bAttachStart = on else cc.bAttachEnd = on end
  if first then c.bDisconnectedA = not on else c.bDisconnectedB = not on end
  cc:WakeUp()
end
local function letGo(physics)
  local h = inHand
  inHand = nil
  if not h or not ok(h.sp) or not ok(h.c) or dying(h.c) then return end
  if h.grab then
    if ok(h.a) and ok(h.a.PhysicsGrabber) and ok(h.a:GetGrabbedObject()) then h.a.PhysicsGrabber:ReleaseObject(false) end
    return
  end
  if h.snap ~= nil then h.c.bCanSnapFromStretching = h.snap and true or false end
  h.sp:K2_DetachFromComponent(1, 1, 1, true)
  pin(h.c, h.sp, false)
  if physics then h.sp:SetSimulatePhysics(true) end
end
local function freeHands() return ok(pawn) and not ok(pawn:GetGrabbedObject()) and ok(pawn.PhysicsGrabber) end

local function borrow(item, f)
  local inv = pawn.WeightInventory
  local before = ok(inv) and ok(item) and inv:GetNumItems(item) or nil
  if before and before < 10 then inv:AddItem(item, { ItemCount = 10 }, true, false) end
  local good, e = pcall(f)
  if before then
    local now = inv:GetNumItems(item)
    if now > before then inv:RemoveItem(item, now - before, -1, true)
    elseif now < before then inv:AddItem(item, { ItemCount = before - now }, true, true) end
  end
  if not good then log("cable error: " .. tostring(e)) end
end
local HANDS = { "hand_r", "r_hand", "Hand_R", "RightHand", "ik_hand_r" }
local function toAvatar(a, c, sp, s)
  letGo(false)
  local mesh, bone = a.Mesh, nil
  if ok(mesh) then
    for _, n in ipairs(HANDS) do
      if mesh:DoesSocketExist(FName(n)) then bone = n; break end
    end
  end
  local to = ok(mesh) and bone and mesh or a:K2_GetRootComponent()

  quiet(c.Cable)
  sp:SetSimulatePhysics(false)
  local r = sp:K2_AttachToComponent(to, bone and FName(bone) or none(), 2, 2, 1, false)
  pin(c, sp, true)
  remember(s, c)
  local snap = c.bCanSnapFromStretching
  inHand = { c = c, sp = sp, s = s, a = a, to = to, bone = bone, t = os.clock(), snap = snap }
  c.bCanSnapFromStretching = false
  log("avatar: holding cable = " .. tostring(r) .. ", bone " .. tostring(bone))
  return true
end

function api.hold(s, itemPath, peerSock)
  W.lastItem = itemPath or W.lastItem
  return (try(function()
    local a = avatar()
    if not a or not ok(s) then return false end
    if inHand and ok(inHand.c) and inHand.s:GetAddress() == s:GetAddress() then return true end
    if ok(peerSock) then
      log("detaching the cable end for the avatar")
      peerSock:BreakConnection(nil)
    end
    local c, sp = cableAt(s)
    if c then
      thaw(c:GetAddress())
      return toAvatar(a, c, sp, s)
    end
    if s:IsSocketConnectedOrHasCable() then
      log("the socket has a cable but it was not found in the world")
      return false
    end
    local item = itemPath and asset(itemPath)
    if not item or not freeHands() then return false end
    borrow(item, function()
      log("creating the cable")
      plug(s, pawn)
      local hc, hs = heldCable(pawn)
      if hc then allCables[hc:GetAddress()] = hc end
      if not hc then log("cable not created"); return end
      pawn.PhysicsGrabber:ReleaseObject(false)
      if ok(hc) and not dying(hc) then
        toAvatar(a, hc, hs, s)
      end
    end)
    return inHand ~= nil
  end)) or false
end
function api.drop()
  try(function()
    if inHand then
      log("avatar: drops the cable")
      letGo(true)
    end
  end)
end
function api.removeCable(s)
  try(function()
    if not ok(s) then return end
    if inHand and inHand.s:GetAddress() == s:GetAddress() then letGo(false) end
    log("cable removed: " .. tostring(sockKey[s:GetAddress()]))
    s:ReleaseSocketCable(avatar())
  end)
end

local nextGrow, lastShape = 0, 0
local function growHeld(now)
  if not inHand or now < nextGrow then return end
  nextGrow = now + 0.1
  local h = inHand
  if not ok(h.c) or dying(h.c) or not ok(h.s) or not ok(h.a) or dying(h.a) then
    inHand = nil
    return
  end
  local e, p = h.sp:K2_GetComponentLocation(), h.a:K2_GetActorLocation()
  local away = math.sqrt((e.X - p.X) ^ 2 + (e.Y - p.Y) ^ 2 + (e.Z - p.Z) ^ 2)
  if not h.grab then
    local at = h.sp:GetAttachParent()
    if not ok(at) or at:GetAddress() ~= h.to:GetAddress() then
      h.lost = (h.lost or 0) + 1
      h.sp:K2_AttachToComponent(h.to, h.bone and FName(h.bone) or none(), 2, 2, 1, false)
    end
    pin(h.c, h.sp, true)
  end
  if now - h.t > 0.8 and not h.checked then
    h.checked = true
    log(string.format("held cable: distance from avatar %.0f, reattached %d, method %s", away, h.lost or 0, h.grab and "grab" or "attach"))
    if away > 350 and not h.grab and ok(h.a.PhysicsGrabber) then
      letGo(true)
      h.a.PhysicsGrabber:GrabSelected(h.sp, h.sp:K2_GetComponentLocation(), none())
      local g = h.a:GetGrabbedObject()
      log("second method, grabbed = " .. tostring(ok(g)))
      inHand = { c = h.c, sp = h.sp, s = h.s, a = h.a, to = h.to, bone = h.bone, t = now, grab = true }
      return
    end
  end
  if now - lastShape < 1 or ok(h.s:GetConnectedSocket()) or h.c.Cable.bDisableSimulation then return end
  local a = h.s:K2_GetComponentLocation()
  local d = math.sqrt((a.X - e.X) ^ 2 + (a.Y - e.Y) ^ 2 + (a.Z - e.Z) ^ 2)
  local len = h.c:GetCableLength()
  if len and d * 1.15 > len and (h.grown or 0) < 400 then
    h.grown = (h.grown or 0) + 1
    quiet(h.c.Cable)
    h.c:AddSegments(h.sp:GetAddress() == h.c.SphereA:GetAddress() and 0 or 1, 1)
  end
end

local still = {}
local function redraw(cc)
  if cc:IsVisible() then
    cc:SetVisibility(false, false)
    cc:SetVisibility(true, false)
  end
end
thaw = function(addr)
  local e = still[addr]
  still[addr] = nil
  if e and e.frozen and ok(e.c) and not dying(e.c) then
    e.c.Cable.bDisableSimulation = false
    e.c.Cable:WakeUp()
  end
end
local function ends(c)
  local a, b = c.SphereA:K2_GetComponentLocation(), c.SphereB:K2_GetComponentLocation()
  return { a.X, a.Y, a.Z, b.X, b.Y, b.Z }
end
local nextStill, stillLog = 0, 0
local function near(sp, s)
  local a, b = sp:K2_GetComponentLocation(), s:K2_GetComponentLocation()
  return (a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2 < 80 * 80
end

local function fixEnds(c, s, o)
  local A, B = c.SphereA, c.SphereB
  local as, ao, bs, bo = near(A, s), near(A, o), near(B, s), near(B, o)
  if (as and bo) or (ao and bs) then return false end
  local good, bad, to
  if as or ao then good, bad, to = A, B, as and o or s
  elseif bs or bo then good, bad, to = B, A, bs and o or s
  else return false end
  bad:SetSimulatePhysics(false)
  if ok(bad:GetAttachParent()) then bad:K2_DetachFromComponent(1, 1, 1, false) end
  bad:K2_AttachToComponent(to, none(), 2, 2, 1, false)
  pin(c, bad, true)
  local p = bad:K2_GetComponentLocation()
  log(string.format("cable end put back on its socket: %.0f %.0f %.0f, done %s", p.X, p.Y, p.Z, tostring(near(bad, to))))
  return true
end
W.fixEnds = fixEnds
local function settle(now)
  if now < nextStill then return end
  nextStill = now + 0.1
  local mine = ok(pawn) and heldCable(pawn) or nil
  for addr, e in pairs(still) do
    try(function()
      if not ok(e.c) or dying(e.c) then still[addr] = nil; return end
      local linked = ok(e.s) and ok(e.s:GetConnectedSocket())
      local count = #e.c.Cable.Particles
      if not e.frozen and count ~= e.count then
        e.count = count
        return
      end
      if linked and (e.fixes or 0) < 6 and not (mine and mine:GetAddress() == addr) and not (inHand and ok(inHand.c) and inHand.c:GetAddress() == addr) then
        if fixEnds(e.c, e.s, e.s:GetConnectedSocket()) then
          e.fixes = (e.fixes or 0) + 1
          if e.frozen then
            e.at = ends(e.c)
            redraw(e.c.Cable)
          end
        end
      end
      local held = (mine and mine:GetAddress() == addr) or (inHand and ok(inHand.c) and inHand.c:GetAddress() == addr)
      if e.frozen then
        local p, moved = ends(e.c), false
        for i = 1, 6 do if math.abs(p[i] - e.at[i]) > 8 then moved = true end end
        if not linked or held or moved then thaw(addr) end
      elseif linked and not held and e.shaped and #e.c.Cable.Particles == e.count then

        local a, b = e.c.SphereA:GetAttachParent(), e.c.SphereB:GetAttachParent()
        if (ok(a) and W.boatOf(a)) or (ok(b) and W.boatOf(b)) then still[addr] = nil; return end
        e.frozen, e.at = true, ends(e.c)
        local cc = e.c.Cable
        cc.bDisableSimulation = true
        redraw(cc)
        if stillLog < 12 then
          stillLog = stillLog + 1
          local ps = cc.Particles
          local f, l = ps[1].position, ps[#ps].position
          log(string.format("connected cable kept still: %d points, length %.0f, ends %.0f %.0f %.0f / %.0f %.0f %.0f, shape %.0f %.0f %.0f / %.0f %.0f %.0f", #ps, cc.CableLength,
            e.at[1], e.at[2], e.at[3], e.at[4], e.at[5], e.at[6], f.X, f.Y, f.Z, l.X, l.Y, l.Z))
        end
      elseif now - e.t > 8 then
        still[addr] = nil
      end
    end)
  end
end
W.still = function() return still end

local shapeLog = 0
function api.shape(s)
  return (try(function()
    local c = cableOf(s)
    if not c then return end
    local ps = c.Cable.Particles
    local n = #ps
    if n < 2 or n > 400 then return end
    local out = {}
    for i = 1, n do
      local p = ps[i].position
      out[i] = string.format("%.1f,%.1f,%.1f", p.X, p.Y, p.Z)
    end
    return table.concat(out, ";") .. "\t" .. string.format("%.1f", c.Cable.CableLength)
  end))
end
function api.setShape(s, pts, len)
  try(function()
    local c = cableOf(s)
    if not c then return end
    lastShape = os.clock()
    local cc = c.Cable
    local a = c.SphereA:K2_GetComponentLocation()
    local function d2(p) return (p[1] - a.X) ^ 2 + (p[2] - a.Y) ^ 2 + (p[3] - a.Z) ^ 2 end
    local rev = d2(pts[#pts]) < d2(pts[1])
    quiet(cc)
    local ps = cc.Particles
    local n = #ps

    local fz = still[c:GetAddress()]
    if n >= 2 and n < #pts and not (fz and fz.frozen) and not cc.bDisableSimulation and not ok(s:GetConnectedSocket()) then
      local want = math.max(#pts, (c.MinSegments or 1) + 1, 2)
      local diff = math.min(20, want - n)
      if diff > 0 then
        resize(c, diff, c.bDisconnectedA and 0 or 1)
        ps = cc.Particles
        n = #ps
      end
    end
    if n < 2 then return end
    for i = 1, n do
      local f = (i - 1) / (n - 1)
      if rev then f = 1 - f end
      local q = f * (#pts - 1) + 1
      local k = math.min(math.floor(q), #pts - 1)
      local u, p, r = q - k, pts[k], pts[k + 1]
      local x, y, z = p[1] + (r[1] - p[1]) * u, p[2] + (r[2] - p[2]) * u, p[3] + (r[3] - p[3]) * u
      local e = ps[i]
      local pos, old = e.position, e.OldPosition
      pos.X, pos.Y, pos.Z = x, y, z
      old.X, old.Y, old.Z = x, y, z
    end

    if len and len > 1 and len < 100000 then cc.CableLength = len end
    cc:WakeUp()

    redraw(cc)
    local ca = c:GetAddress()
    local e = still[ca]
    if e then
      e.t, e.shaped = os.clock(), true
      if e.frozen then e.at = ends(c) end
    else
      still[ca] = { c = c, s = s, t = os.clock(), shaped = true }
    end
    if shapeLog < 3 then
      shapeLog = shapeLog + 1
      local chk = cc.Particles[n].position
      local want = rev and pts[1] or pts[#pts]
      log(string.format("cable shape: %d points on %d, reversed %s, written %s", #pts, n, tostring(rev), tostring(math.abs(chk.X - want[1]) < 1)))
    end
  end)
end

local function dropCable(addr)
  local c = cables[addr]
  if not c then return end
  cables[addr] = nil
  if ok(c.a) and not dying(c.a) then c.a:K2_DestroyActor() end
end
local function drawCable(s, o)
  local cls = StaticFindObject("/Script/CableComponent.CableActor")
  if not ok(cls) then return end
  local l, e = s:K2_GetComponentLocation(), o:K2_GetComponentLocation()
  local d = math.sqrt((l.X - e.X) ^ 2 + (l.Y - e.Y) ^ 2 + (l.Z - e.Z) ^ 2)
  if d > 5000 then return end
  local c = world:SpawnActor(cls, { X = l.X, Y = l.Y, Z = l.Z }, Rot.make(0, 0, 0))
  if not ok(c) then return end
  local cc = c.CableComponent
  cc.CableLength = d * 1.1
  cc.CableWidth = 4.0
  cc.EndLocation = { X = 0, Y = 0, Z = 0 }
  cc:SetAttachEndToComponent(o, none())
  cables[s:GetAddress()] = { a = c, s = s }
end

local nextSweep = 0
local function sweepCables(now)
  if now < nextSweep then return end
  nextSweep = now + 0.25
  for addr, c in pairs(cables) do
    local alive = ok(c.s) and api.peer(c.s)
    if not ok(c.a) then cables[addr] = nil
    elseif alive == false or alive == "-" then try(dropCable, addr) end
  end
end

local function matchCount(c)
  local n = #c.Cable.Particles
  if n >= 2 and c.Cable.NumSegments ~= n - 1 then c.Cable.NumSegments = n - 1 end
  return n
end
local function fit(c, s, o)
  local a, b = s:K2_GetComponentLocation(), o:K2_GetComponentLocation()
  local n = math.floor(math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) * 0.05)
  local count = matchCount(c)
  local want = math.max(2, math.min(count, n))
  if count > want then
    local min, allow = c.MinSegments, c.bAllowRemoveSegments
    c.MinSegments, c.bAllowRemoveSegments = 1, true
    c:AddSegments(1, want - count)
    c.MinSegments, c.bAllowRemoveSegments = min, allow
    count = matchCount(c)
  end
  return n < 2 or count <= n + 1
end

local function nativeLink(s, o)
  local lib = cableLib()
  local c = cableOf(s) or cableOf(o)
  if not c and inHand and ok(inHand.c) and not dying(inHand.c) and (inHand.s:GetAddress() == s:GetAddress() or inHand.s:GetAddress() == o:GetAddress()) then c = inHand.c end
  local fresh = not c
  if fresh then
    local item = W.lastItem and asset(W.lastItem)
    local cls = item and item.CableClass
    if type(cls) ~= "userdata" or not cls:IsValid() then return false end
    local l = s:K2_GetComponentLocation()
    c = world:SpawnActor(cls, { X = l.X, Y = l.Y, Z = l.Z }, Rot.make(0, 0, 0))
    if not ok(c) then return false end
    allCables[c:GetAddress()] = c
  end
  local ca = c:GetAddress()
  thaw(ca)
  if inHand and ok(inHand.c) and inHand.c:GetAddress() == ca then letGo(false) end
  quiet(c.Cable)
  c.SphereA:SetSimulatePhysics(false)
  c.SphereB:SetSimulatePhysics(false)
  if not fresh then lib:DisconnectCable(c, false) end
  if not fit(c, s, o) then
    log("cable too long for the game function: " .. #c.Cable.Particles .. " points")
    if fresh then c:K2_DestroyActor() end
    return false
  end
  lib:ConnectCable(c, s, o)
  matchCount(c)
  local to = s:GetConnectedSocket()
  local good = ok(to) and to:GetAddress() == o:GetAddress()
  if good then

    for _, sp in ipairs({ c.SphereA, c.SphereB }) do
      local at = sp:GetAttachParent()
      if ok(at) and (at:GetAddress() == s:GetAddress() or at:GetAddress() == o:GetAddress()) then
        sp:K2_DetachFromComponent(1, 1, 1, false)
        sp:K2_AttachToComponent(at, none(), 2, 2, 1, false)
      end
    end
    remember(s, c)
    remember(o, c)
    still[ca] = { c = c, s = s, t = os.clock() }
    c.Cable:WakeUp()
  end
  log(string.format("connected with the game function: %s, %s cable", tostring(good), fresh and "new" or "existing"))
  return good
end
function api.link(s, o, fallback)
  try(function()
    if not (ok(s) and ok(o)) then return end
    local good, res = pcall(nativeLink, s, o)
    if good and res then return end
    if not good then log("cable error: " .. tostring(res)) end
    if not fallback then
      if not freeHands() then return end
      local c, sp = cableAt(s)
      local to = o
      if not c then
        c, sp = cableAt(o)
        to = s
      end
      local item = c and c.CableItem or (W.lastItem and asset(W.lastItem)) or nil
      borrow(item, function()
        if c then
          thaw(c:GetAddress())
          letGo(true)
          pawn.PhysicsGrabber:GrabSelected(sp, sp:K2_GetComponentLocation(), none())
        elseif item then
          log("creating the cable")
          plug(s, pawn)
          to = o
        end
        local hc = heldCable(pawn)
        if hc then
          plug(to, pawn)
          remember(s, hc)
          remember(o, hc)
          local ca = hc:GetAddress()
          still[ca] = still[ca] or { c = hc, s = s, t = os.clock() }
          if ok(s:GetConnectedSocket()) then pcall(fixEnds, hc, s, o) end
          if ok(pawn:GetGrabbedObject()) then pawn.PhysicsGrabber:ReleaseObject(false) end
        else
          log("cable end not grabbed")
        end
      end)
      log("connected with the real cable = " .. tostring(api.peer(s) == sockKey[o:GetAddress()]))
      return
    end
    if not (s:IsSocketAvailable() and o:IsSocketAvailable()) then return end
    letGo(true)
    log("cable connected (fallback): " .. tostring(sockKey[s:GetAddress()]))
    s:EstablishConnection(o, 1)
    if not cableAt(s) and not cableAt(o) then try(drawCable, s, o) end
  end)
end
function api.unlink(s, hold)
  try(function()
    if not ok(s) then return end
    local uc = cableOf(s)
    if uc then thaw(uc:GetAddress()) end
    log("cable disconnected: " .. tostring(sockKey[s:GetAddress()]))
    s:BreakConnection(nil)
  end)
end

function api.lever(a)
  return try(function()
    if not ok(a) then return end
    return a.Value, a.ResetTarget
  end)
end
function api.setLever(a, v, r)
  try(function()
    if not ok(a) or dying(a) then return end
    a.Value = v
    a.ResetTarget = r
    a.bResetting = false
    a.bChangedValue = true
    a:WakeUp()
  end)
end

function api.leverOn(a)
  return (try(function()
    if not ok(a) then return nil end
    return a.bIsOn and true or false
  end))
end

function api.trip(a, on)
  try(function()
    if not ok(a) or dying(a) then return end
    local p = a:GetParentModule()
    local before = ok(p) and p.DesiredModuleState or nil
    local shown, rest = a.Value, a.ResetTarget
    a.Value = on and 0.0 or 1.0
    a:SetValue(on and 1.0 or 0.0, false)
    log("button " .. (on and "pressed" or "released") .. " by the other player: " .. a:GetFName():ToString() .. " type " .. tostring(a.SwitchType))
    a.Value, a.ResetTarget = shown, rest
    a.bIsOn = on
    if before and ok(p) and p.DesiredModuleState ~= before then p:SetDesiredModuleState(before) end
  end)
end

function api.platPos(a)
  return (try(function() if ok(a) then return a.PlatformDistance end end))
end
local platLog = {}
function api.setPlat(a, d)
  try(function()
    if not ok(a) or dying(a) then return end
    local c = a.MovingPlatformComponent
    if not ok(c) then return end
    local pl = a.Platform
    local before = ok(pl) and pl:K2_GetComponentLocation() or nil
    local x, y, z
    if before then x, y, z = before.X, before.Y, before.Z end
    a.PlatformDistance = d
    c:UpdatePlatformLocation()
    local addr = a:GetAddress()
    if x and (platLog[addr] or 0) < 3 then
      platLog[addr] = (platLog[addr] or 0) + 1
      local l = pl:K2_GetComponentLocation()
      log(string.format("elevator %s: distance %.0f, moved %.1f %.1f %.1f, state %s", a:GetFName():ToString(), d, l.X - x, l.Y - y, l.Z - z, tostring(c.State)))
    end
  end)
end

function api.doorPos(h)
  return (try(function() if ok(h.a) then return h.a.DoorPosition end end))
end
function api.setDoorPos(h, v)
  try(function() if ok(h.a) and not dying(h.a) then h.a:SetDoorPosition(v, true) end end)
end

local ma = { now = os.clock, log = function(s) log(s) end }
function ma.onEvent(p) if p then burstWatch = { p = p, t = os.clock() + 8 } end end
function ma.send(...) if core and core.connected then Net.send(table.concat({ ... }, "\t")) end end
function ma.pos(a)
  return (try(function()
    if not ok(a) then return end
    local l = a:K2_GetActorLocation()
    return { x = l.X, y = l.Y, z = l.Z }
  end))
end
function ma.eggDead(a)
  return (try(function()
    if not ok(a) then return nil end
    if a.EggSackInfo.bDestroyed or a.EggSackInfoGenerated.bDestroyed then return true end
    return false
  end))
end
local STATICS = "/Script/Engine.Default__GameplayStatics"
local function damage(a, amount)
  local gs, dt = StaticFindObject(STATICS), StaticFindObject("/Script/Engine.DamageType")
  if not ok(gs) or not ok(dt) or not ok(pawn) then return end
  local ctl = pawn:GetController()
  return gs:ApplyDamage(a, amount, ok(ctl) and ctl or nil, pawn, dt)
end
function ma.eggHealth(a)
  return (try(function() if ok(a) then return a.EggSackInfo.Health end end))
end
function ma.hurt(a, v)
  try(function() if ok(a) and not dying(a) then damage(a, v) end end)
end
function ma.burst(a, mul)
  try(function()
    if not ok(a) or dying(a) then return end
    local hp = a.EggSackInfo.Health
    local r = damage(a, math.max(1.0, hp) * 1.05 * (mul or 1))
    log(string.format("egg sack: remote damage x%d, health %.1f -> %.1f, dealt %s, burst %s", mul or 1, hp, a.EggSackInfo.Health, tostring(r), tostring(a.EggSackInfo.bDestroyed)))
  end)
end
function ma.forceBurst(a)
  try(function()
    if not ok(a) or dying(a) then return end
    log("egg sack: still intact, partial burst")
    a:DestroyEgg(false)
  end)
end
function ma.removeEgg(a)
  try(function() if ok(a) and not dying(a) and ok(subsystem) then subsystem:DestroyActor(a, 0.0) end end)
end
function ma.hideEgg(a)
  try(function()
    if not ok(a) or dying(a) then return end
    a:SetActorHiddenInGame(true)
    a:SetActorEnableCollision(false)
  end)
end
local handler, handlerTry, handlerCount = nil, 0, -1
local fabLog2 = 0
local function swarm()
  if handler and ok(handler) then return handler end
  local now = os.clock()
  if now < handlerTry then return end
  handlerTry = now + 5
  local best, bn, count = nil, -1, 0
  local all = FindAllOf("VoyageSwarmHandler") or {}
  if not next(all) then all = { FindFirstOf("VoyageSwarmHandler") } end
  for _, h in pairs(all) do
    if ok(h) then
      count = count + 1
      local n = #h.ActiveParticles
      if n > bn then best, bn = h, n end
    end
  end
  if count ~= handlerCount then
    handlerCount = count
    log("swarm handlers: " .. count .. ", monsters in the busiest: " .. bn)
  end
  handler = best
  if ok(handler) then return handler end
  handler = nil
end
local handlerCheck = 0
local function recheckSwarm()
  local now = os.clock()
  if now < handlerCheck then return end
  handlerCheck = now + 3
  if handler and ok(handler) and #handler.ActiveParticles == 0 then handler, handlerTry = nil, 0 end
end
local swarmLog = false
function ma.active()
  return (try(function()
    recheckSwarm()
    local h = swarm()
    if not h then return end
    local list = h.ActiveParticles
    local n = #list
    if n > 2000 then return end
    local out = {}
    for i = 1, n do out[i] = list[i] end
    if not swarmLog then
      swarmLog = true
      log("active swarm monsters: " .. n)
    end
    return out
  end))
end
function ma.particle(k)
  return (try(function()
    local h = swarm()
    if not h or k < 0 or k + 1 > #h.Particles then return end
    local l = h.Particles[k + 1].Location
    return { x = l.X, y = l.Y, z = l.Z }
  end))
end
function ma.kill(k)
  try(function()
    local h = swarm()
    if h and k >= 0 and k + 1 <= #h.Particles then h:KillParticle(k) end
  end)
end
function ma.steer(k, x, y, z)
  try(function()
    local h = swarm()
    if not h or k < 0 or k + 1 > #h.Particles then return end
    local p = h.Particles[k + 1]
    local l, v = p.Location, p.Velocity
    local dx, dy, dz = x - l.X, y - l.Y, z - l.Z
    if dx * dx + dy * dy + dz * dz > 250000 then
      l.X, l.Y, l.Z = x, y, z
      v.X, v.Y, v.Z = 0, 0, 0
    else
      v.X, v.Y, v.Z = dx * 6, dy * 6, dz * 6
    end
  end)
end
function ma.npcAlive(a)
  return (try(function()
    if not ok(a) or dying(a) then return nil end
    return a:IsAlive() and true or false
  end))
end
-- dead even if the game is already removing it (npcAlive answers "unknown" for an actor on its way out)
function ma.npcDead(a)
  return (try(function()
    if not ok(a) then return false end
    local s = a.SurvivalComponent
    if ok(s) and s.bIsDead then return true end
    return not a:IsAlive()
  end)) or false
end
function ma.npcPose(a)
  return (try(function()
    if not ok(a) or dying(a) or not ok(pawn) then return end
    local l = a:K2_GetActorLocation()
    if dist(l.X, l.Y, l.Z) > 8000 then return end
    return { x = l.X, y = l.Y, z = l.Z, w = Rot.w(a:K2_GetActorRotation()) }
  end))
end
function ma.npcMove(a, x, y, z, yaw)
  try(function()
    if not ok(a) or dying(a) then return end
    local l = a:K2_GetActorLocation()
    local d = math.sqrt((l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2)
    if d < 60 then return end
    local k = d > 600 and 1 or 0.4
    a:K2_TeleportTo({ X = l.X + (x - l.X) * k, Y = l.Y + (y - l.Y) * k, Z = l.Z + (z - l.Z) * k }, Rot.make(0, yaw, 0))
  end)
end
function ma.npcKill(a)
  try(function()
    if not ok(a) or dying(a) then return end
    log("enemy killed by the other player: " .. a:GetFName():ToString())
    local s = a.SurvivalComponent
    if ok(s) then s:SetAttributeValue(8, 0.0, true) end
  end)
end
function ma.addr(a) return (try(function() if ok(a) then return a:GetAddress() end end)) end
function ma.connected() return core and core.connected or false end
function ma.nearPeer(a, r)
  return (try(function()
    local av = W.avatar and W.avatar()
    if not ok(a) or not ok(av) then return false end
    local l, p = a:K2_GetActorLocation(), av:K2_GetActorLocation()
    return (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2 < r * r
  end)) or false
end
function ma.npcClass(a)
  return (try(function()
    if not ok(a) then return end
    local c = path(a:GetClass())
    if c:match("^/Game/[%w_/%.%-]+$") then return c end
  end))
end
function ma.canSpawnNpc(x, y, z) return (try(function() return ok(pawn) and ok(world) and dist(x, y, z) < SPAWN_RADIUS end)) or false end
local npcSpawnLog = 0
function ma.npcSpawn(cls, x, y, z, yaw)
  return (try(function()
    local c = asset(cls)
    if not ok(c) then return end
    local a = world:SpawnActor(c, { X = x, Y = y, Z = z }, Rot.make(0, yaw, 0))
    if not ok(a) then
      local gs = StaticFindObject(STATICS)
      local r = math.rad(yaw) / 2
      local t = { Rotation = { X = 0, Y = 0, Z = math.sin(r), W = math.cos(r) }, Translation = { X = x, Y = y, Z = z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
      a = gs:BeginDeferredActorSpawnFromClass(world, c, t, 1, nil, 0)
      if ok(a) then a = gs:FinishSpawningActor(a, t, 0) end
      log("monster copy placed anyway: " .. tostring(ok(a)))
    end
    if not ok(a) then return end
    if npcSpawnLog < 10 then
      npcSpawnLog = npcSpawnLog + 1
      log("monster copied from the host: " .. a:GetClass():GetFName():ToString())
    end
    return a
  end))
end
function ma.npcDestroy(a)
  try(function() if ok(a) and not dying(a) then a:K2_DestroyActor() end end)
end

local weather, weatherTry, timeNext, timeLog = nil, 0, 0, 0
local function weatherSys()
  if ok(weather) then return weather end
  local now = os.clock()
  if now < weatherTry then return end
  weatherTry = now + 5
  weather = FindFirstOf("VoyageWeatherSubsystem")
  if ok(weather) then return weather end
  weather = nil
end
local function readTime()
  local ws = weatherSys()
  if not ws then return end
  local t = ws.CurrentWorldState.Time
  return t.TimeOfDay, t.Sunset
end
local CLIMATE = { "MaxTemp", "MinTemp", "Temperature", "Precipitation", "Thunder", "CloudCoverage", "FogDensity" }
local WIND = { "Direction", "SpeedInKm" }
local WAVES = { "NumWaves", "Seed", "Randomness", "MinWavelength", "MaxWavelength", "WavelengthFalloff", "MinAmplitude", "MaxAmplitude",
  "AmplitudeFalloff", "DirectionAngularSpreadDeg", "SmallWaveSteepness", "LargeWaveSteepness", "SteepnessFalloff" }
local weatherLog = 0
local function readWeather()
  local ws = weatherSys()
  if not ws then return end
  local st, out = ws.CurrentWorldState, {}
  for _, n in ipairs(CLIMATE) do out[#out + 1] = string.format("%.4f", st.Climate[n]) end
  for _, n in ipairs(WIND) do out[#out + 1] = string.format("%.3f", st.Wind[n]) end
  for _, n in ipairs(WAVES) do out[#out + 1] = string.format("%.4f", st.Waves[n]) end
  return table.concat(out, ",")
end
local function fillWeather(st, v)
  local i = 0
  for _, n in ipairs(CLIMATE) do i = i + 1; st.Climate[n] = v[i] end
  for _, n in ipairs(WIND) do i = i + 1; st.Wind[n] = v[i] end
  for _, n in ipairs(WAVES) do
    i = i + 1
    if n == "NumWaves" or n == "Seed" then st.Waves[n] = math.floor(v[i] + 0.5) else st.Waves[n] = v[i] end
  end
end
local function writeWeather(v)
  local ws = weatherSys()
  if not ws then return end
  local before = ws.CurrentWorldState.Climate.Precipitation
  fillWeather(ws.CurrentWorldState, v)
  pcall(function()
    local c, w = ws.CurrentClimate, ws.CurrentWind
    for i, n in ipairs(CLIMATE) do c[n] = v[i] end
    for i, n in ipairs(WIND) do w[n] = v[#CLIMATE + i] end
  end)
  local ls = FindFirstOf("VoyageLevelScriptActor")
  if ok(ls) then
    local good, err = pcall(function()
      local st = ls:GetWorldState()
      fillWeather(st, v)
      st.Time.TimeOfDay = ws.CurrentWorldState.Time.TimeOfDay
      ls:SetWorldState(st, 1.0)
    end)
    if not good and weatherLog < 3 then log("weather: SetWorldState failed: " .. tostring(err)) end
  end
  if weatherLog < 8 then
    weatherLog = weatherLog + 1
    log(string.format("weather from the host: rain %.2f -> %.2f, thunder %.2f, clouds %.2f, waves %.0f-%.0f",
      before, ws.CurrentWorldState.Climate.Precipitation, v[5], v[6], v[13], v[14]))
  end
end
local function writeTime(v)
  local ws = weatherSys()
  if not ws then return end
  local before = ws.CurrentWorldState.Time.TimeOfDay
  ws.CurrentWorldState.Time.TimeOfDay = v
  local ls = FindFirstOf("VoyageLevelScriptActor")
  if ok(ls) then
    local st = ls:GetWorldState()
    if st and st.Time then
      st.Time.TimeOfDay = v
      ls:SetWorldState(st, 0.0)
    end
  end
  if timeLog < 6 then
    timeLog = timeLog + 1
    log(string.format("time of day from the host: %.3f -> %.3f (now %.3f)", before, v, ws.CurrentWorldState.Time.TimeOfDay))
  end
end

-- ---------- quests (quests.lua) ----------
W.Quests = require("quests")
W.qa = { now = os.clock, log = function(s) log(s) end, byId = {}, list = nil }
function W.qa.connected() return core and core.connected or false end
function W.qa.send(...) if core and core.connected then Net.send(table.concat({ ... }, "\t")) end end
function W.qa.sub()
  local s = W.qa.subsystem
  if not ok(s) then
    s = FindFirstOf("VoyageQuestSubsystem")
    W.qa.subsystem, W.qa.list = s, nil
  end
  if ok(s) and ok(W.controller) then return s, W.controller end
end
function W.qa.unwrap(v)
  if type(v) == "userdata" and v.type and v:type() == "RemoteUnrealParam" then return v:get() end
  return v
end
-- every quest the game knows, with its path; listed once (the list does not change during a session)
function W.qa.quests(sub)
  if W.qa.list then return W.qa.list end
  local l, seen = {}, {}
  local function add(q)
    q = W.qa.unwrap(q)
    if not ok(q) then return end
    local id = path(q)
    if seen[id] or not id:match("^/[%w_/%.%-]+$") then return end
    seen[id] = true
    l[#l + 1] = { q = q, id = id }
    W.qa.byId[id] = q
  end
  try(function() sub.Quests:ForEach(function(_, v) add(v) end) end)
  try(function()
    sub.QuestObjects:ForEach(function(_, v)
      local o = W.qa.unwrap(v)
      if ok(o) then add(o:GetQuest()) end
    end)
  end)
  if #l == 0 then return l end
  W.qa.list = l
  log("quests: " .. #l .. " known to the game")
  return l
end
function W.qa.snapshot()
  return (try(function()
    local sub, pc = W.qa.sub()
    if not sub then return end
    local out = {}
    for _, e in ipairs(W.qa.quests(sub)) do
      if ok(e.q) then
        local s = sub:GetQuestStatus(pc, e.q)
        if type(s) == "number" and s >= 3 and s <= 8 then
          local q = { s = s, t = {} }
          if s ~= 6 then
            local o = sub:GetQuestObject(pc, e.q)
            if ok(o) then
              e.q.Tasks:ForEach(function(k)
                local i = W.qa.unwrap(k)
                if type(i) == "number" and o:IsTaskCompleted(i) then q.t[i] = true end
              end)
            end
          end
          out[e.id] = q
        end
      else
        W.qa.list = nil
      end
    end
    return out
  end))
end
function W.qa.find(id)
  local q = W.qa.byId[id]
  if not ok(q) then
    q = StaticFindObject(id)
    if ok(q) then W.qa.byId[id] = q end
  end
  if ok(q) then return q end
end
function W.qa.start(id, n)
  try(function()
    local sub, pc = W.qa.sub()
    local q = sub and W.qa.find(id)
    if not q then return end
    -- two ways in: the normal start, then the bare one if the game refused (prerequisites it thinks are missing)
    if n == 1 then sub:StartQuest(pc, q, {}) else sub:BeginQuest(pc, q) end
  end)
end
function W.qa.completeTask(id, i)
  try(function()
    local sub, pc = W.qa.sub()
    local q = sub and W.qa.find(id)
    if q then sub:CompleteTask(pc, q, i) end
  end)
end
function W.qa.complete(id)
  try(function()
    local sub, pc = W.qa.sub()
    local q = sub and W.qa.find(id)
    if q then sub:CompleteQuest(pc, q, true) end
  end)
end

-- ---------- weather zones and the world clock (weather.lua) ----------
-- Kept inside W: this file is close to Lua's limit of 200 local variables.
W.Weather = require("weather")
W.wa = { now = os.clock, log = function(s) log(s) end, spawners = {}, zoneLog = 0 }
function W.wa.connected() return core and core.connected or false end
function W.wa.send(...) if core and core.connected then Net.send(table.concat({ ... }, "\t")) end end
function W.wa.addr(a) return (try(function() if ok(a) then return a:GetAddress() end end)) end
function W.wa.alive(a) return (try(function() return ok(a) and not dying(a) end)) or false end
-- the zones the game spawned while playing or restored from the save, not the ones that are part of the map
function W.wa.zones()
  local out = {}
  for _, a in pairs(FindAllOf("WeatherVolumeActor_C") or {}) do
    try(function()
      if ok(a) and not dying(a) and not a:HasAnyFlags(RF_WAS_LOADED) then out[#out + 1] = a end
    end)
  end
  return out
end
function W.wa.read(a)
  return (try(function()
    if not ok(a) or dying(a) then return end
    local vol = a.Volume
    if not ok(vol) then return end
    local cls = path(a:GetClass())
    if not cls:match("^/Game/[%w_/%.%-]+$") then return end
    local function n(v) return tonumber(v) or 0 end
    local function ref(o)
      if not ok(o) then return end
      local p = path(o)
      if #p < 300 and p:match("^/[%w_/%.%-]+$") then return p end
    end
    local l = a:K2_GetActorLocation()
    local z = { id = a:GetFName():ToString():gsub("[^%w_%-]", "_"):sub(1, 80), class = cls, x = l.X, y = l.Y, z = l.Z,
      radius = n(vol.Radius), height = n(vol.Height), range = n(vol.InterpolationRange), priority = n(vol.Priority),
      multiplier = n(vol.Multiplier), mask = math.floor(n(vol.WeatherMask)) % 256, time = n(a.CurrentTime),
      length = n(a.CurveLengthSeconds), scale = n(a.CurveMultiplier), dynamic = a.Dynamic == true,
      preset = ref(vol.WeatherPreset), curve = ref(a.WeatherCurve), climate = {}, wind = {} }
    for i, name in ipairs(CLIMATE) do z.climate[i] = n(vol.Climate[name]) end
    for i, name in ipairs(WIND) do z.wind[i] = n(vol.Wind[name]) end
    return z
  end))
end
function W.wa.fill(a, z)
  local vol = a.Volume
  if ok(vol) then
    local p = z.preset and asset(z.preset)
    if p then vol.WeatherPreset = p end
    vol.Radius, vol.Height, vol.InterpolationRange, vol.Priority, vol.Multiplier = z.radius, z.height, z.range, z.priority, z.multiplier
    vol.WeatherMask = z.mask
    for i, name in ipairs(CLIMATE) do vol.Climate[name] = z.climate[i] end
    for i, name in ipairs(WIND) do vol.Wind[name] = z.wind[i] end
  end
  local cv = z.curve and asset(z.curve)
  if cv then a.WeatherCurve = cv end
  a.Dynamic, a.CurveLengthSeconds, a.CurveMultiplier, a.CurrentTime = z.dynamic, z.length, z.scale, z.time
end
function W.wa.spawn(z)
  return (try(function()
    if not ok(world) then return end
    local c = asset(z.class)
    if not ok(c) then
      log("weather: zone class not found here: " .. z.class)
      return
    end
    -- like the game's own spawner: the zone gets its values before it starts, so it registers with the right preset
    local a
    pcall(function()
      local gs = StaticFindObject(STATICS)
      local t = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = z.x, Y = z.y, Z = z.z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
      a = gs:BeginDeferredActorSpawnFromClass(world, c, t, 1, nil, 0)
      if ok(a) then
        pcall(W.wa.fill, a, z)
        a = gs:FinishSpawningActor(a, t, 0)
      end
    end)
    local how = "before it started"
    if not ok(a) then
      a = world:SpawnActor(c, { X = z.x, Y = z.y, Z = z.z }, Rot.make(0, 0, 0))
      how = "after it started"
    end
    if not ok(a) then
      log("weather: the game refused to create a zone")
      return
    end
    local good, err = pcall(W.wa.fill, a, z)
    if not good then
      log("weather: zone values not accepted: " .. tostring(err))
      pcall(function() a:K2_DestroyActor() end)
      return
    end
    pcall(function() a:ForceUpdate() end)
    if W.wa.zoneLog < 12 then
      W.wa.zoneLog = W.wa.zoneLog + 1
      log(string.format("weather zone copied from the host (%s): %s, radius %.0f, rain %.2f, thunder %.2f, clouds %.2f, strength %.2f",
        how, (z.preset or "no preset"):match("[^/%.]+$") or "?", z.radius, z.climate[4], z.climate[5], z.climate[6], z.multiplier))
    end
    return a
  end))
end
function W.wa.write(a, z)
  try(function()
    if not ok(a) or dying(a) then return end
    local l = a:K2_GetActorLocation()
    if (l.X - z.x) ^ 2 + (l.Y - z.y) ^ 2 + (l.Z - z.z) ^ 2 > 100 * 100 then
      a:K2_TeleportTo({ X = z.x, Y = z.y, Z = z.z }, Rot.make(0, 0, 0))
    end
    local vol = a.Volume
    if ok(vol) then
      if math.abs(vol.Radius - z.radius) > 1 then vol.Radius = z.radius end
      if math.abs(vol.Priority - z.priority) > 0.001 then vol.Priority = z.priority end
    end
    if math.abs(a.CurrentTime - z.time) > 3 then a.CurrentTime = z.time end
    if math.abs(a.CurveMultiplier - z.scale) > 0.001 then a.CurveMultiplier = z.scale end
    if math.abs(a.CurveLengthSeconds - z.length) > 0.5 then a.CurveLengthSeconds = z.length end
  end)
end
function W.wa.destroy(a)
  try(function() if ok(a) and not dying(a) then a:K2_DestroyActor() end end)
end
-- the game's random weather spawners make nothing new while this PC follows the host
function W.wa.stopSpawning()
  for _, s in pairs(FindAllOf("BP_DynamicWeatherSpawner_C") or {}) do
    try(function()
      if not ok(s) then return end
      local ad = s:GetAddress()
      if not W.wa.spawners[ad] then W.wa.spawners[ad] = { s = s, n = s.MaxActive } end
      s.MaxActive = 0
    end)
  end
end
function W.wa.resumeSpawning()
  for _, e in pairs(W.wa.spawners) do
    try(function() if ok(e.s) then e.s.MaxActive = e.n end end)
  end
  W.wa.spawners = {}
end
function W.wa.clock()
  return (try(function()
    local t = FindFirstOf("BP_PersistentWorldTime_C")
    if ok(t) then return tonumber(t.WorldTime) end
  end))
end
function W.wa.setClock(v)
  try(function()
    local t = FindFirstOf("BP_PersistentWorldTime_C")
    if ok(t) then t.WorldTime = v end
  end)
end
function W.wa.shiftClock(d)
  try(function()
    local t = FindFirstOf("BP_PersistentWorldTime_C")
    if ok(t) then t.TimeOffset = t.TimeOffset + d end
  end)
end

local floaters, floatNext, floatScan, floatLog = {}, 0, 0, false
local function scanFloaters()
  local cls = StaticFindObject("/Script/Water.BuoyancyComponent")
  if not ok(cls) then return end
  local names = {}
  for _, c in pairs(FindAllOf("BuoyancyComponent") or {}) do
    try(function()
      local a = c:GetOwner()
      if not ok(a) or dying(a) then return end
      local addr = a:GetAddress()
      if floaters[addr] then return end
      local reg = byAddr[addr]
      if reg and (reg.boat or reg.pid or reg.mover) then return end
      if a:IsA(StaticFindObject("/Script/Engine.Pawn")) then return end
      if kindOf(a).boat or onBoard(a) or attachedToBoat(a) then return end
      local key = stateKey(a)
      if not key then return end
      floaters[addr] = { a = a, key = key }
      local n = a:GetClass():GetFName():ToString()
      names[n] = (names[n] or 0) + 1
    end)
  end
  if not floatLog or next(names) then
    floatLog = true
    local l = {}
    for n, c in pairs(names) do l[#l + 1] = n .. " x" .. c end
    log("floating objects shared: " .. (#l > 0 and table.concat(l, ", ") or "none"))
  end
end
local floatByKey = {}

local nearList, nearNext, knockNext, knockLog = {}, 0, 0, 0
local function velOf(a)
  local root = a:K2_GetRootComponent()
  if not ok(root) or not root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) or not root:IsSimulatingPhysics(none()) then return end
  local v = root:GetPhysicsLinearVelocity(none())
  return { X = v.X, Y = v.Y, Z = v.Z }
end
local boatVel = {}
local function speedOf(a)
  local v = velOf(a)
  if not v then return 0 end
  local l = a:K2_GetActorLocation()
  for _, b in ipairs(boatVel) do
    if (l.X - b.X) ^ 2 + (l.Y - b.Y) ^ 2 + (l.Z - b.Z) ^ 2 < 3000 * 3000 then
      v = { X = v.X - b.v.X, Y = v.Y - b.v.Y, Z = v.Z - b.v.Z }
      break
    end
  end
  return math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
end
local function knocks(now)
  if not core.connected then return end
  local host = Net.role == "H"
  if now >= nearNext then
    nearNext = now + 1
    nearList = {}
    local p = pawn:K2_GetActorLocation()
    local function add(key, a)
      if not ok(a) or dying(a) then return end
      local l = a:K2_GetActorLocation()
      local d = (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2
      if d < 1500 * 1500 or (host and d < 6000 * 6000) then nearList[#nearList + 1] = { key, a } end
    end
    for k, a in pairs(core.items) do try(add, k, a) end
    for k, a in pairs(core.movers) do try(add, k, a) end
  end
  if now < knockNext then return end
  knockNext = now + 0.15
  boatVel = {}
  for _, b in pairs(boats.boats) do
    try(function()
      if not ok(b.h) then return end
      local l, v = b.h:K2_GetActorLocation(), b.h:GetVelocity()
      boatVel[#boatVel + 1] = { X = l.X, Y = l.Y, Z = l.Z, v = { X = v.X, Y = v.Y, Z = v.Z } }
    end)
  end
  local p = pawn:K2_GetActorLocation()
  local rt = core.remoteT or {}
  for _, e in ipairs(nearList) do
    local key, a = e[1], e[2]
    try(function()
      if not ok(a) or dying(a) or core.trail[key] or (rt[key] and now - rt[key] < 2) then return end
      local sp = speedOf(a)
      if sp < 25 then return end
      local l = a:K2_GetActorLocation()
      local mine = sp >= 40 and (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 + (l.Z - p.Z) ^ 2 < 600 * 600

      if mine or host then
        core.trail[key] = now + 3
        if knockLog < 30 then
          knockLog = knockLog + 1
          log(string.format("moving by itself, shared: %s (%.0f cm/s)", a:GetClass():GetFName():ToString(), sp))
        end
      end
    end)
  end
end

function W.extras(now)
  if not core or not ok(pawn) then return end
  try(knocks, now)
  local host = Net.role == "H"

  if host and core.connected and now >= timeNext then
    timeNext = now + 2
    local v, sunset = readTime()
    if v then W.send("h\t" .. string.format("%.4f", v) .. "\t" .. string.format("%.3f", sunset or 0) .. "\t" .. (readWeather() or "")) end
  end

  if now >= floatScan then
    floatScan = now + 10
    scanFloaters()
    floatByKey = {}
    for addr, f in pairs(floaters) do
      if ok(f.a) and not dying(f.a) then floatByKey[f.key] = f else floaters[addr] = nil end
    end
  end
  if host and core.connected and now >= floatNext then
    floatNext = now + 0.2
    for _, f in pairs(floaters) do
      if ok(f.a) and not dying(f.a) then
        local l, r = f.a:K2_GetActorLocation(), f.a:K2_GetActorRotation()
        if dist(l.X, l.Y, l.Z) < SPAWN_RADIUS then
          local q = f.sent
          if not q or math.abs(q.X - l.X) + math.abs(q.Y - l.Y) + math.abs(q.Z - l.Z) > 4 or now - f.t > 3 then
            f.sent, f.t = { X = l.X, Y = l.Y, Z = l.Z }, now
            W.send(string.format("f\t%s\t%.1f\t%.1f\t%.1f\t%.2f\t%.2f\t%.2f", f.key, l.X, l.Y, l.Z, Rot.p(r), Rot.w(r), Rot.r(r)))
          end
        end
      end
    end
  end
end

local brokenLog = 0
function W.broken(a)
  if not core or not core.connected or not ok(pawn) then return end
  local n = path(a)
  if not n:find("_UAID_", 1, true) or #n > 400 then return end
  local dc = StaticFindObject("/Script/Voyage.VoyageDestructibleObjectComponent")
  local l = a:K2_GetActorLocation()
  if dist(l.X, l.Y, l.Z) > 3000 then return end
  local destructible = ok(dc) and ok(a:GetComponentByClass(dc))
  if brokenLog < 30 then
    brokenLog = brokenLog + 1
    log("map piece removed here: " .. a:GetClass():GetFName():ToString() .. (destructible and " (breakable)" or ""))
  end
  if destructible then W.send("e\t" .. n) end
end

local fabEcho, fabLog = false, 0
local weatherAt, weatherLast = nil, nil
local function fabKey(a)
  local n = path(a)
  if n:find("_UAID_", 1, true) then return n end
  local l = a:K2_GetActorLocation()
  return string.format("fab/%.0f,%.0f,%.0f", l.X / 50, l.Y / 50, l.Z / 50)
end
function W.fabEvent(a, fn)
  if fabEcho or not core or not core.connected or not ok(a) or not ok(pawn) then return end
  local l = a:K2_GetActorLocation()
  if dist(l.X, l.Y, l.Z) > 3000 then return end
  if fabLog < 30 then
    fabLog = fabLog + 1
    log("fabricator " .. fn .. ": " .. a:GetClass():GetFName():ToString())
  end
  W.send("a\t" .. fabKey(a) .. "\t" .. fn)
end

function W.extraReceive(k, f)
  if not core then return end
  if k == "a" then
    local key, fn = f[1], f[2]
    if not key or #key > 400 or not (fn == "OnFabricationStarted" or fn == "OnFabricationFinished" or fn == "OnFabricationCancelled" or fn == "OnFabricationPaused" or fn == "OnFabricationResumed") then return end
    for _, a in pairs(FindAllOf("VoyageFabricator") or {}) do
      if ok(a) and not dying(a) and fabKey(a) == key then
        fabEcho = true
        local good, err = pcall(function() a[fn](a) end)
        fabEcho = false
        log("fabricator " .. fn .. " from the friend: " .. (good and "ok" or tostring(err)))
        return
      end
    end
    log("fabricator not found here: " .. key)
    return
  end
  if k == "h" then
    if Net.role == "H" then return end
    local v, sunset = tonumber(f[1]), tonumber(f[2])
    if not v or v ~= v or v < -1 or v > 100000 then return end
    local mine = readTime()
    if not mine then return end
    local span = (sunset and sunset > 1.5) and 24 or 1
    local d = math.abs(mine - v)
    if d > span / 2 then d = span - d end
    if d > span * 0.003 then writeTime(v) end
    local wv = {}
    for x in (f[3] or ""):gmatch("[^,]+") do
      local n = tonumber(x)
      if not n or n ~= n or math.abs(n) > 1e7 then return end
      wv[#wv + 1] = n
    end
    if #wv == 22 then
      local mineW = readWeather()
      if mineW ~= f[3] then
        local now = os.clock()
        if not weatherAt or now - weatherAt > 4 or weatherLast ~= f[3] then
          weatherAt, weatherLast = now, f[3]
          writeWeather(wv)
        end
      end
    end
  elseif k == "f" then
    if Net.role == "H" then return end
    local fl = floatByKey[f[1] or ""]
    local x, y, z, pp, w, r = tonumber(f[2]), tonumber(f[3]), tonumber(f[4]), tonumber(f[5]), tonumber(f[6]), tonumber(f[7])
    if not fl or not (x and y and z and pp and w and r) or not ok(fl.a) or dying(fl.a) then return end
    local l = fl.a:K2_GetActorLocation()
    if (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2 < 9 then return end
    fl.a:K2_TeleportTo({ X = x, Y = y, Z = z }, Rot.make(pp, w, r))
  elseif k == "e" then
    local n = f[1]
    if not n or #n > 400 or not n:find("_UAID_", 1, true) or not n:match("^/Game/[%w_/%.%-:]+$") then return end
    local a = StaticFindObject(n)
    if ok(a) and not dying(a) then
      log("map piece removed by the friend: " .. a:GetClass():GetFName():ToString())
      a:K2_DestroyActor()
    end
  end
end

function api.privateLoot(a)
  return mobs and mobs:isPrivateLoot(ma.pos(a)) or false
end

function api.canSpawn(r) return ok(pawn) and dist(r.x, r.y, r.z) < SPAWN_RADIUS end

function api.spawn(r)
  return try(function()
    local cls = asset(r.class)
    if not cls then log("class not found " .. r.class); return end
    local list = {}
    for _, it in ipairs(r.items) do
      local o = asset(it.path)
      if o then list[#list + 1] = { o, it.n } end
    end
    if #list == 0 then log("item data not found"); return end
    local a = world:SpawnActor(cls, { X = r.x, Y = r.y, Z = r.z }, Rot.make(r.p, r.w, r.r))
    if not ok(a) then log("spawn failed"); return end
    local inv = a.InternalInventory
    for _, it in ipairs(list) do inv:AddItem(it[1], { ItemCount = it[2] }, true, true) end
    a:UpdateMeshFromItems(false)
    local pid = pidOf(a, true)
    if not pid then log("item created without a persistent id"); return end
    byAddr[a:GetAddress()] = { keys = {}, pid = pid }
    return pid, a
  end)
end

function api.move(a, r)
  try(function()
    if not ok(a) or dying(a) then return end
    local addr = a:GetAddress()
    local h = held[addr]
    if not h then
      local root = a:K2_GetRootComponent()
      h = { a = a, c = ok(root) and root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) and root or nil }
      held[addr] = h
    end
    h.to, h.t = r, os.clock()
  end)
end
local ZERO = { X = 0, Y = 0, Z = 0 }
local function angle(f, t) return f + ((t - f + 180) % 360 - 180) * 0.5 end
local function soften(h)
  if h.soft then return end
  h.soft = {}
  local function one(c)
    if type(c) == "userdata" and c:type() == "RemoteUnrealParam" then c = c:get() end
    if not ok(c) or c:GetCollisionEnabled() == 0 then return end
    local e = { c = c }
    for ch = 0, 31 do
      if c:GetCollisionResponseToChannel(ch) == 2 then
        e[#e + 1] = ch
        c:SetCollisionResponseToChannel(ch, 1)
      end
    end
    h.soft[#h.soft + 1] = e
  end
  local list = h.a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.PrimitiveComponent"))
  if type(list) == "table" then for _, c in pairs(list) do one(c) end
  else list:ForEach(function(_, c) one(c) end) end
  if h.c and ok(h.c) then
    h.grav = h.c:IsGravityEnabled()
    h.c:SetEnableGravity(false)
  end
end
local function harden(h)
  local soft = h.soft
  if not soft then return end
  h.soft = nil
  for _, e in ipairs(soft) do
    try(function()
      if not ok(e.c) then return end
      for _, ch in ipairs(e) do e.c:SetCollisionResponseToChannel(ch, 2) end
    end)
  end
  try(function()
    if not (h.c and ok(h.c) and h.grav) then return end
    h.c:SetEnableGravity(true)
    if not ok(h.a:GetAttachParentActor()) then h.c:WakeRigidBody(none()) end
  end)
end
local function moveHeld(now)
  for addr, h in pairs(held) do
    if not ok(h.a) or dying(h.a) then
      held[addr] = nil
    elseif now - h.t > 0.5 then
      held[addr] = nil
      harden(h)
    else
      try(function()
        local l, r, t = h.a:K2_GetActorLocation(), h.a:K2_GetActorRotation(), h.to
        local on = t.deck and boatPose(t.f)
        if on then
          local x, y, z, yaw = Boats.toWorld(on, t.deck[1], t.deck[2], t.deck[3], t.deck[4])
          t = { x = x, y = y, z = z, p = t.p, w = yaw, r = t.r, held = t.held }
        end
        local dx, dy, dz = t.x - l.X, t.y - l.Y, t.z - l.Z
        local d2 = dx * dx + dy * dy + dz * dz
        local up = h.a:GetAttachParentActor()
        if ok(up) then
          local boat = up:IsA(StaticFindObject("/Script/Voyage.VoyageBoatPawn"))
          local far = boat and 30 or 100
          if d2 < far * far then
            harden(h)
            return
          end
          h.a:K2_DetachFromActor(1, 1, 1)
          if ok(h.a:GetAttachParentActor()) then return end
          if h.c and ok(h.c) then h.c:SetSimulatePhysics(true) end
        end

        if t.held then h.rest = nil
        elseif d2 < 64 or (h.rest and d2 < 1600) then
          h.rest = true
          harden(h)
          return
        else h.rest = nil end
        soften(h)
        local phys = h.c and ok(h.c) and h.c:IsSimulatingPhysics(none())
        local done = false
        if not phys or d2 > 160000 then
          done = h.a:K2_TeleportTo({ X = t.x, Y = t.y, Z = t.z }, Rot.make(t.p, t.w, t.r))
          if done == false and now - (h.forced or 0) > 0.5 then
            h.forced = now
            h.a:SetActorEnableCollision(false)
            h.a:K2_TeleportTo({ X = t.x, Y = t.y, Z = t.z }, Rot.make(t.p, t.w, t.r))
            h.a:SetActorEnableCollision(true)
            done = true
          end
        end
        if phys and not done then

          local function v(d) return math.max(-1500, math.min(1500, d * 10)) end
          local bx, by = 0, 0
          if on then
            local bv = on.a:K2_GetRootComponent():GetPhysicsLinearVelocity(none())
            bx, by = bv.X, bv.Y
          end
          h.c:SetPhysicsLinearVelocity({ X = bx + v(dx), Y = by + v(dy), Z = v(dz) }, false, none())
          h.c:SetPhysicsAngularVelocityInDegrees(ZERO, false, none())
          h.a:K2_SetActorRotation(Rot.make(angle(Rot.p(r), t.p), angle(Rot.w(r), t.w), angle(Rot.r(r), t.r)), true)
        end
      end)
    end
  end
end

function api.modDescribe(a)
  return (try(function()
    if not ok(a) or dying(a) then return end
    local r = api.pose(a)
    r.class = path(a:GetClass())
    return r
  end))
end
function api.modSpawn(key, r)
  try(function()
    if not r.class:find("^/Game/Blueprints/") then return end
    local cls = asset(r.class)
    if not cls then log("class not found " .. r.class); return end

    for k2, h2 in pairs(core.movers) do
      if ok(h2) and not dying(h2) and not k2:find("^new") and path(h2:GetClass()) == r.class then
        local l2 = h2:K2_GetActorLocation()
        if (l2.X - r.x) ^ 2 + (l2.Y - r.y) ^ 2 + (l2.Z - r.z) ^ 2 < 900 then
          log("module already here: " .. r.class)
          return
        end
      end
    end
    local a = world:SpawnActor(cls, { X = r.x, Y = r.y, Z = r.z }, Rot.make(r.p, r.w, r.r))
    if not ok(a) then log("spawn failed"); return end
    modKey[a:GetAddress()] = key
    log("put down by the other player: " .. a:GetFName():ToString())
    -- built in place on a boat: nothing but the boat can carry it along, so it is fixed to it
    pcall(function()
      local t = r.f and boatPose(r.f)
      local root = a:K2_GetRootComponent()
      if t and ok(root) and not (root:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) and root:IsSimulatingPhysics(none())) then
        a:K2_AttachToActor(t.a, none(), 1, 1, 1, false)
        log("fixed to the boat: " .. a:GetFName():ToString())
      end
    end)
    if not byAddr[a:GetAddress()] then register(a, false) end
  end)
end

function api.grabbed()
  return try(function()
    local c = pawn:GetGrabbedObject()
    if not ok(c) then return end
    local a = c:GetOwner()
    if not ok(a) then return end
    local reg = byAddr[a:GetAddress()]
    if reg and reg.pid then return reg.pid, a end

    if reg and reg.mover and c:IsA(StaticFindObject("/Script/Engine.PrimitiveComponent")) and c:IsSimulatingPhysics(none()) then return reg.mover, a end
  end)
end

function W.reset() modKey = {}; known, still, unknownSock, capacity = {}, {}, {}, {}; inHand, cableClass, shapeLog = nil, nil, 0; W.newWait = nil end
local function reset()
  if core then log("world session closed") end
  if W.zones then try(W.zones.lost, W.zones) end
  W.zones, W.quests = nil, nil
  W.qa.subsystem, W.qa.list, W.qa.byId = nil, nil, {}
  core, since, byAddr, class, queue, scanned, scanned2, subsystem = nil, nil, {}, {}, {}, false, false, nil
  sockKey, held, cables, allCables, moduleClass, sockClass = {}, {}, {}, {}, nil, nil
  W.reset()
  mobs, boxes, boats, power, handler, swarmLog = nil, nil, nil, nil, nil, false
  deckKey, baseCache, driving, helms = nil, {}, nil, {}
  lamps, lampLog = 0, 0
  floaters, floatByKey, floatLog, weather, timeLog = {}, {}, false, nil, 0
  nearList, burstWatch, handlerCount = {}, nil, -1
  Tag.forget()
  Gear.drop()
end

function W.start()
  RegisterBeginPlayPostHook(function(ctx)
    if core and #queue < 20000 then queue[#queue + 1] = { ctx:get(), os.clock() } end
  end)
  RegisterEndPlayPreHook(function(ctx, reason)
    if not core then return end
    local addr = ctx:get():GetAddress()
    local reg = byAddr[addr]
    if not reg then
      if reason:get() == 0 then try(W.broken, ctx:get()) end
      return
    end
    byAddr[addr] = nil
    if reg.loose then mobs:looseEnd(ctx:get(), addr) end
    local why = reason:get()
    if why == 0 and (reg.pid or reg.mover or reg.egg) then
      local far = true
      try(function()
        if not ok(pawn) then return end
        local l = ctx:get():K2_GetActorLocation()
        far = dist(l.X, l.Y, l.Z) > (reg.egg and 8000 or 3000)
      end)
      if far then why = 3 end
    end
    for _, k in ipairs(reg.keys) do core:stateRemove(k) end
    if reg.egg then mobs:eggRemove(reg.egg, why) end
    if reg.npc then mobs:npcRemove(reg.npc) end
    if reg.box then boxes:remove(reg.box) end
    for _, mk in ipairs(reg.machine or {}) do boxes:remove(mk) end
    if reg.boat then
      boats:remove(reg.boat)
      baseCache = {}
    end
    if reg.door then core:doorRemove(reg.door) end
    if reg.lever then core:leverRemove(reg.lever) end
    if reg.plat then core:platRemove(reg.plat) end
    if reg.power then power:remove(reg.power) end
    if reg.mover then
      core:moverRemove(reg.mover)
      core:modEnd(reg.mover, why)
    end
    modKey[addr] = nil
    for _, s in ipairs(reg.socks or {}) do
      core:sockRemove(s[1])
      sockKey[s[2]] = nil
    end
    held[addr] = nil
    allCables[addr] = nil
    if reg.pid then core:itemEnd(reg.pid, why, try(label, ctx:get())) end
  end)
  -- a creature's death, the moment it happens: the regular look can miss it when the game removes the body at once
  do
    local good, err = pcall(RegisterHook, "/Script/Voyage.VoyageBaseCharacter:OnSurvivalDeath", function(ctx)
      try(function()
        if not mobs then return end
        local a = ctx:get()
        if not ok(a) then return end
        local addr = a:GetAddress()
        local reg = byAddr[addr]
        mobs:npcDied(addr, reg and reg.npc or nil)
      end)
    end)
    if not good then log("hook OnSurvivalDeath not available: " .. tostring(err)) end
  end
  for _, fn in ipairs({ "OnFabricationStarted", "OnFabricationFinished", "OnFabricationCancelled", "OnFabricationPaused", "OnFabricationResumed" }) do
    local good, err = pcall(RegisterHook, "/Script/Voyage.VoyageFabricator:" .. fn, function(ctx) try(W.fabEvent, ctx:get(), fn) end)
    if not good then log("hook " .. fn .. " not available: " .. tostring(err)) end
  end
  for _, fn in ipairs({ "QueueItem", "SetPaused", "CancelCurrentItem", "NotifyBuildCompleted" }) do
    pcall(RegisterHook, "/Script/Voyage.VoyageFabricatorComponent:" .. fn, function(ctx)
      try(function()
        if fabLog2 >= 30 then return end
        fabLog2 = fabLog2 + 1
        local c = ctx:get()
        local o = c:GetOwner()
        log("fabricator component " .. fn .. " on " .. (ok(o) and o:GetClass():GetFName():ToString() or "?") .. ", queue " .. #c.ItemQueue)
      end)
    end)
  end
  RegisterLoadMapPreHook(function()
    reset()
    pawn = nil
    if W.onReset then W.onReset() end
  end)
  log("ready")
end

local lastFrame, slowFrames = 0, 0
function W.frame()
  lastFrame = os.clock()
  if not core or not ok(pawn) then return end
  local now = os.clock()
  try(core.tickPlats, core, now, true)
  local a = W.avatar and W.avatar()
  local ctl = W.controller
  if ok(ctl) and ok(world) then try(Tag.update, ok(a) and not dying(a) and a or nil, world, Net.connected and (Net.peer or "Player") or nil, ctl, now) end
end

function W.send(l) if Net.connected then Net.send(l) end end

local function scan()
  scanned = true
  subsystem = FindFirstOf("VoyagePersistentSubsystem")
  for _, pc in pairs(FindAllOf("VoyagePersistentActorComponent") or {}) do
    try(function() core:note(string.format("%d", pc.PersistentUniqueIdRuntime)) end)
  end
  for _, cn in ipairs({ "ModulesConnectCable", "VoyageDynamicMeshActor", "VoyageDoorActor", "VoyageModuleGenericSwitchActor", "VoyageEggSackActor", "VoyageNPCBaseCharacter", "VoyageBoatPawn", "BP_LightBase_C", "BP_Ladder_Extendable_C" }) do
    for _, a in pairs(FindAllOf(cn) or {}) do try(register, a, false) end
  end
  for _, m in pairs(FindAllOf("VoyageModuleComponent") or {}) do
    try(function()
      local o = m:GetOwner()
      if ok(o) and not byAddr[o:GetAddress()] then register(o, false) end
    end)
  end
  for _, i in pairs(FindAllOf("VoyageBaseInventoryComponent") or {}) do
    try(function()
      local o = i:GetOwner()
      if ok(o) and not byAddr[o:GetAddress()] then
        local k = kindOf(o)
        if k.box then register(o, false) end
      end
    end)
  end
  for _, s in pairs(FindAllOf("ModuleSocketComponent") or {}) do
    try(function()
      local o = s:GetOwner()
      if ok(o) and not byAddr[o:GetAddress()] then
        local k = kindOf(o)
        if k.sock then register(o, false) end
      end
    end)
  end
  local items, st = 0, 0
  for _ in pairs(core.items) do items = items + 1 end
  for _ in pairs(core.states) do st = st + 1 end
  local eg, np = 0, 0
  for _ in pairs(mobs.eggs) do eg = eg + 1 end
  for _ in pairs(mobs.npcs) do np = np + 1 end
  local pn = 0
  for _ in pairs(core.plats) do pn = pn + 1 end
  log("elevators and platforms: " .. pn)
  local bn = 0
  for _ in pairs(boxes.boxes) do bn = bn + 1 end
  log("containers: " .. bn)
  log("lights on board: " .. lamps)
  log(string.format("scan: %d items, %d states, %d sockets, %d egg sacks, %d enemies", items, st, #core.sockOrder, eg, np))
  scanned2 = true
end

function W.tick(p, w, onPeer, vehicle)
  driving = vehicle
  local now = os.clock()
  Net.update(now)
  pawn = p
  since = since or now
  world = w
  if now - since < WARMUP then return end
  if not core then
    core = Core.new(api, Net.role)
    mobs = Mobs.new(ma)
    boxes = Boxes.new(xa)
    boats = Boats.new(ba)
    power = Power.new(pa)
    W.zones = W.Weather.new(W.wa)
    W.quests = W.Quests.new(W.qa)
    Net.discard()
  end
  core.tag = Net.role
  W.zones.host = Net.role == "H"
  mobs.host = Net.role == "H"
  boats.host = Net.role == "H"
  boxes.host = boats.host
  power.host = boats.host
  if not scanned then scan() end

  local batch, keep = queue, {}
  queue = {}
  for i, e in ipairs(batch) do
    if i > 150 then
      keep[#keep + 1] = e
    else
      try(function()
        local a = e[1]
        if not ok(a) or byAddr[a:GetAddress()] then return end
        if not register(a, not a:HasAnyFlags(RF_WAS_LOADED)) and now - e[2] < 2 then keep[#keep + 1] = e end
      end)
    end
  end
  for _, e in ipairs(queue) do keep[#keep + 1] = e end
  queue = keep

  Net.receive(function(l)
    local t = l:sub(1, 2)
    local k = t:sub(1, 1)
    if t == "P\t" or t == "E\t" then onPeer(k, l:sub(3))
    elseif t == "A\t" or t == "J\t" or t == "B\t" then Gear.receive(k, l:sub(3))
    elseif t == "I\t" then try(Gear.play, avatar(), l:sub(3))
    elseif t == "i\t" or t == "b\t" or t == "r\t" then
      local f = {}
      for v in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
      local s = k == "i" and boxes or k == "b" and boats or power
      try(s.receive, s, f)
    elseif t == "h\t" or t == "f\t" or t == "e\t" or t == "a\t" then
      local f = {}
      for v in (l:sub(3) .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
      try(W.extraReceive, k, f)
    elseif t == "k\t" then
      local f = {}
      for v in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
      if W.zones then try(W.zones.receive, W.zones, f) end
    elseif t == "q\t" then
      local f = {}
      for v in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
      if W.quests then try(W.quests.receive, W.quests, f) end
    elseif t:sub(2) == "\t" and Mobs.types[k] then
      local f = {}
      for v in (l:sub(3) .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = v end
      table.insert(f, 1, k)
      try(mobs.receive, mobs, f)
    else
      if t == "Q\t" then
        Gear.forget()
        boxes:snapshot()
        boats:wake()
        power:resend()
      end
      if W.onOther and W.onOther(l) then return end
      try(core.receive, core, l)
    end
  end)
  core:setConnected(Net.connected)
  core:tick()
  if core.held and core.movers[core.held] then
    local hr = byAddr[core.movers[core.held]:GetAddress()]
    for _, sk in ipairs(hr and hr.socks or {}) do
      local so = core.socks[sk]
      if so and so.has then core:touch(sk) end
    end
  end
  try(mobs.tick, mobs)
  try(W.zones.tick, W.zones)
  if W.quests then try(W.quests.tick, W.quests) end
  if not core.connected and W.zones.stopped then try(W.zones.lost, W.zones) end
  try(W.extras, now)
  if not core.connected and next(helms) then
    for _, e in pairs(helms) do
      if e.off then
        try(function()
          e.off = nil
          if ok(e.a) and not dying(e.a) then e.a:SetActorEnableCollision(true) end
        end)
      end
    end
  end
  if core.connected then
    try(boxes.tick, boxes, now)
    try(boats.tick, boats, now)
    try(power.tick, power, now)
  end
  if core.connected and ok(pawn) then
    try(Gear.scan, pawn, now, Net.send)
    try(Gear.montages, pawn, now, Net.send)
  end
  try(Gear.show, avatar(), world, W.aim)
  if now - lastFrame <= 0.15 and lastFrame > 0 then slowFrames = 0
  else
    slowFrames = slowFrames + 1
    if slowFrames == 25 then log("frame timer not available: using the normal one") end
    W.frame()
    lastFrame = 0
  end
  moveHeld(now)
  sweepCables(now)
  try(growHeld, now)
  try(settle, now)
  Net.flush()
end

return W
