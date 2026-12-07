-- Offline check of quests.lua: two fake PCs exchange quest progress and each catches up with the other.
-- Run with Lua 5.4:  lua tests/test_quests.lua mod/ue4ss/Mods/LastCaretakerCoop/Scripts/quests.lua
local Quests = dofile(arg[1])
local bad = 0
local function check(name, got, want)
  if got == want then print("ok   " .. name) else print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want)); bad = bad + 1 end
end

local now = 0
local A, B = "/Game/Data/Quests/DA_Quest_A.DA_Quest_A", "/Game/Data/Quests/DA_Quest_B.DA_Quest_B"
-- one fake PC: quests = { [id] = { s = status, t = { [index] = true } } }; "deaf" makes the game ignore every call
local function pc(deaf)
  local w = { quests = {}, out = {}, logs = {}, calls = 0 }
  local api = {
    now = function() return now end, connected = function() return true end,
    log = function(s) w.logs[#w.logs + 1] = s end,
    send = function(...) w.out[#w.out + 1] = { ... } end,
    snapshot = function()
      local c = {}
      for id, q in pairs(w.quests) do
        c[id] = { s = q.s, t = {} }
        for i in pairs(q.t) do c[id].t[i] = true end
      end
      return c
    end,
    start = function(id) w.calls = w.calls + 1; if not deaf then w.quests[id] = { s = 4, t = {} } end end,
    completeTask = function(id, i) w.calls = w.calls + 1; if not deaf then w.quests[id].t[i] = true end end,
    complete = function(id) w.calls = w.calls + 1; if not deaf then w.quests[id].s = 6 end end,
  }
  w.q = Quests.new(api)
  return w
end
local function deliver(from, to)
  for _, m in ipairs(from.out) do to.q:receive(m) end
  from.out = {}
end
local function round(a, b, n)
  for _ = 1, n or 1 do
    now = now + 2.5
    a.q:tick(); b.q:tick()
    deliver(a, b); deliver(b, a)
  end
end

-- 1. the host has a quest running with one task done; the friend has nothing
local h, g = pc(), pc()
h.quests[A] = { s = 4, t = { [0] = true } }
round(h, g, 3)
check("friend started the quest", g.quests[A] and g.quests[A].s, 4)
check("friend has task 0 done", g.quests[A] and g.quests[A].t[0], true)
check("friend does not have task 1", g.quests[A] and g.quests[A].t[1], nil)

-- 2. the friend finishes task 1 and the quest: the host follows
g.quests[A].t[1] = true
round(h, g, 2)
check("host got task 1", h.quests[A].t[1], true)
g.quests[A].s = 6
round(h, g, 2)
check("host completed the quest", h.quests[A].s, 6)

-- 3. nothing more is sent or called once both agree
local calls = h.calls + g.calls
round(h, g, 3)
check("quiet when in step: no calls", h.calls + g.calls, calls)
check("quiet when in step: no messages", #h.out + #g.out, 0)

-- 4. a quest done from start to finish between two looks, well into the session: the other PC gets it too
h.quests[B] = { s = 6, t = { [0] = true, [1] = true } }
round(h, g, 4)
check("quest finished during the session ends up completed", g.quests[B] and g.quests[B].s, 6)

-- 4b. a quest that was already finished when the session began is not replayed
local h0, g0 = pc(), pc()
h0.quests[B] = { s = 6, t = { [0] = true } }
round(h0, g0, 4)
check("old finished quest not replayed", g0.quests[B], nil)
check("old finished quest: no calls", g0.calls, 0)

-- 5. progress never goes backwards: a failed or aborted quest is not restarted, an unstarted one is not announced
local h2, g2 = pc(), pc()
h2.quests[A] = { s = 4, t = {} }
g2.quests[A] = { s = 8, t = {} }
h2.quests[B] = { s = 1, t = {} }
round(h2, g2, 3)
check("aborted quest left alone", g2.quests[A].s, 8)
check("host not dragged back by the abort", h2.quests[A].s, 4)
check("available quest not announced", g2.quests[B], nil)

-- 6. a game that ignores the calls is asked three times, then left alone
local h3, g3 = pc(), pc(true)
h3.quests[A] = { s = 4, t = {} }
round(h3, g3, 8)
check("three attempts, then stop", g3.calls, 3)
local gave = false
for _, s in ipairs(g3.logs) do if s:find("left alone", 1, true) then gave = true end end
check("giving up is logged", gave, true)

-- 7. rubbish from the network is ignored
local g4 = pc()
g4.q:receive({ "q", "not a path", "4", "0" })
g4.q:receive({ "q", A, "99", "0" })
g4.q:receive({ "q", A, "x", "0" })
g4.q:receive({ "q" })
round(g4, pc(), 2)
check("bad messages start nothing", g4.calls, 0)

print(bad == 0 and "ALL OK" or (bad .. " FAILED"))
os.exit(bad == 0 and 0 or 1)
