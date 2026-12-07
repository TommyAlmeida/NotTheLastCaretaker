-- Quests: each PC tells the other which quests it has running or finished and which tasks are done, and each PC
-- catches up with the other. Progress only goes forward: nothing here abandons, fails or restarts a quest.
--   q quest status tasks     quest = asset path, status = the game's number (4 in progress, 6 completed),
--                            tasks = indexes of the completed tasks ("0,2"), "-" if none
local M = {}
M.__index = M

local RUNNING = { [3] = true, [4] = true, [5] = true } -- starting, in progress, ready to hand in
local DONE, FAILED, ABORTED = 6, 7, 8
local EVERY, TRIES = 2, 3

function M.new(api)
  return setmetatable({ api = api, next = 0, sent = {}, remote = {}, tries = {}, told = 0 }, M)
end

local function tasksOf(q)
  local l = {}
  for i in pairs(q.t or {}) do l[#l + 1] = i end
  table.sort(l)
  return #l > 0 and table.concat(l, ",") or "-"
end

function M:say(s)
  if self.told < 60 then
    self.told = self.told + 1
    self.api.log(s)
  end
end

-- one attempt per look, a few attempts in all: a call that does nothing must not be repeated forever
function M:attempt(key, what, fn)
  local n = (self.tries[key] or 0) + 1
  if n > TRIES then return end
  self.tries[key] = n
  if n == 1 then self:say("quest from the other player: " .. what) end
  fn(n)
  if n == TRIES then self.giveUp = key end
end

function M:apply(id, r, mine)
  local ms = mine and mine.s or 0
  if ms == DONE or ms == FAILED or ms == ABORTED then return end
  local name = id:match("([^/%.]+)$") or id
  if not RUNNING[ms] then
    -- A quest the other PC had already finished when the session began is history, not news: replaying it here
    -- would hand out its rewards again.
    if RUNNING[r.s] or (r.s == DONE and not r.old) then
      self:attempt(id .. "#start", "started " .. name, function(n) self.api.start(id, n) end)
    end
    return
  end
  for i in pairs(r.t) do
    if not (mine.t and mine.t[i]) then
      self:attempt(id .. "#" .. i, "task " .. i .. " of " .. name .. " done", function() self.api.completeTask(id, i) end)
    end
  end
  if r.s == DONE then
    self:attempt(id .. "#done", "completed " .. name, function() self.api.complete(id) end)
  end
end

function M:tick()
  local now = self.api.now()
  if now < self.next or not self.api.connected() then return end
  self.next = now + EVERY
  local snap = self.api.snapshot()
  if not snap then return end
  for id, q in pairs(snap) do
    if RUNNING[q.s] or q.s == DONE then
      local tasks = tasksOf(q)
      local s = q.s .. " " .. tasks
      if self.sent[id] ~= s then
        self.sent[id] = s
        self.api.send("q", id, string.format("%d", q.s), tasks)
      end
    end
  end
  for id, r in pairs(self.remote) do self:apply(id, r, snap[id]) end
  if self.giveUp then
    self:say("quest step not accepted by the game, left alone: " .. self.giveUp)
    self.giveUp = nil
  end
end

function M:receive(f)
  local id, s = f[2], math.tointeger(tonumber(f[3]))
  if not id or #id > 300 or not id:match("^/[%w_/%.%-]+$") or not s or s < 0 or s > 8 then return end
  local r = { s = s, t = {} }
  for n in (f[4] or ""):gmatch("%d+") do
    local i = math.tointeger(tonumber(n))
    if i and i <= 255 then r.t[i] = true end
  end
  local now, was = self.api.now(), self.remote[id]
  self.first = self.first or now
  if was then r.old = was.old and s == DONE else r.old = s == DONE and now - self.first < 10 end
  self.remote[id] = r
  self.next = 0
end

return M
