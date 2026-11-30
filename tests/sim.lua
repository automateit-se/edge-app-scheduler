-- The simulated edge client used by the tests: cfg, app, log, json, lynx, mq, timer, edge, the clock and the
-- gateway's files. All ids and topics are made up.

local S = {}

S.json = { null = setmetatable({}, { __tostring = function() return "null" end }) }
function S.json:encode(v)
  local t = type(v)
  if t == "nil" or v == S.json.null then return "null" end
  if t == "boolean" or t == "number" then return tostring(v) end
  if t == "string" then return '"' .. v:gsub('[%c"\\]', function(c) return string.format("\\u%04x", c:byte()) end) .. '"' end
  if #v > 0 then
    local parts = {}
    for _, x in ipairs(v) do parts[#parts + 1] = S.json:encode(x) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local keys, parts = {}, {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, k in ipairs(keys) do parts[#parts + 1] = S.json:encode(tostring(k)) .. ":" .. S.json:encode(v[k]) end
  return "{" .. table.concat(parts, ",") .. "}"
end
function S.json:decode(s) -- a small but real JSON decoder
  local i = 1
  local function ws() i = s:find("[^ \t\r\n]", i) or #s + 1 end
  local value
  local function str()
    local out = {}
    i = i + 1
    while true do
      local c = s:sub(i, i)
      if c == "" then error("unterminated string") end
      if c == '"' then i = i + 1 break end
      if c == "\\" then
        local n = s:sub(i + 1, i + 1)
        if n == "u" then out[#out + 1] = utf8.char(tonumber(s:sub(i + 2, i + 5), 16)) i = i + 6
        else out[#out + 1] = ({ n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" })[n] or n i = i + 2 end
      else out[#out + 1] = c i = i + 1 end
    end
    return table.concat(out)
  end
  function value()
    ws()
    local c = s:sub(i, i)
    if c == "{" then
      local t = {}
      i = i + 1 ws()
      if s:sub(i, i) == "}" then i = i + 1 return t end
      while true do
        ws() local k = str() ws() i = i + 1
        t[k] = value() ws()
        local d = s:sub(i, i) i = i + 1
        if d == "}" then return t end
        if d ~= "," then error("bad object") end
      end
    elseif c == "[" then
      local t = {}
      i = i + 1 ws()
      if s:sub(i, i) == "]" then i = i + 1 return t end
      while true do
        t[#t + 1] = value() ws()
        local d = s:sub(i, i) i = i + 1
        if d == "]" then return t end
        if d ~= "," then error("bad array") end
      end
    elseif c == '"' then return str()
    elseif s:sub(i, i + 3) == "true" then i = i + 4 return true
    elseif s:sub(i, i + 4) == "false" then i = i + 5 return false
    elseif s:sub(i, i + 3) == "null" then i = i + 4 return S.json.null
    else
      local n = s:match("^-?[%d%.eE+-]+", i)
      if not n then error("bad JSON at " .. i) end
      i = i + #n
      return tonumber(n)
    end
  end
  return value()
end


--- Loads app.lua in a simulated edge client. opts: cfg, now (unix time), schedules (what IoT Open answers, or a
--- function), files ({ [path] = content } for /etc, /run and /sys), dir (where the app keeps its files).
function S.load_app(opts)
  opts = opts or {}
  local sim = { clock = opts.now or 1795000000, tick = 1000, published = {}, handlers = {}, logs = {}, api = {},
    files = opts.files or {}, schedules = opts.schedules or {}, fns = {}, timers = {} }
  local lynx = {
    apiCall = function(method, path)
      sim.api[#sim.api + 1] = method .. " " .. path
      if type(sim.schedules) == "function" then return sim.schedules() end
      return sim.schedules
    end,
    getFunctions = function(filter)
      local out = {}
      for _, f in ipairs(sim.fns) do if f.type == filter.type then out[#out + 1] = f end end
      return out
    end,
    createFunction = function(f) f.id = #sim.fns + 100 sim.fns[#sim.fns + 1] = f return f end,
  }
  local mq = {}
  function mq:sub() end
  function mq:bind(topic, fn) sim.handlers[topic] = fn end
  function mq:pub(topic, payload, retain)
    local p = { topic = topic, payload = S.json:decode(payload), retain = retain }
    sim.published[#sim.published + 1] = p
    if topic == "obj/automateit/scheduler/status" then sim.latestStatus = p end
  end
  local timer = {}
  function timer:after(secs, fn) sim.timers[#sim.timers + 1] = { secs = secs, fn = fn } return { cancel = function() end } end
  local function logger(level) return function(f, ...) sim.logs[#sim.logs + 1] = level .. " " .. string.format(f, ...) end end
  -- the gateway's own files are simulated; the app's directory is real (a temporary one)
  local io_fake = setmetatable({ open = function(p, mode)
    if p:match("^/etc/") or p:match("^/run/") or p:match("^/sys/") then
      local c = sim.files[p]
      if c == nil then return nil end
      return { read = function() return c end, close = function() end }
    end
    return io.open(p, mode)
  end }, { __index = io })
  local os_fake = setmetatable({ time = function(t) if t then return os.time(t) end return sim.clock end }, { __index = os })
  local dir = opts.dir or os.tmpname()
  os.remove(dir)
  local env = setmetatable({
    SCHEDULER_TEST = true, SCHEDULER_DIR = dir,
    cfg = opts.cfg or {},
    app = { id = 7, installation_id = 1001, name = "Schemaläggare" },
    json = S.json, lynx = lynx, mq = mq, timer = timer, io = io_fake, os = os_fake,
    edge = { tick = function() return sim.tick * 1000 end, time = function() return sim.clock * 1000 + 250 end },
    log = { i = logger("I"), e = logger("E"), d = logger("D") },
  }, { __index = _G })
  local M = assert(loadfile("app.lua", "t", env))()
  sim.dir = dir
  --- Moves the clock (and the monotonic clock with it, unless jump) and runs the app's second step.
  function sim.advance(secs, jump)
    sim.clock = sim.clock + secs
    if not jump then sim.tick = sim.tick + secs end
    M.step(sim.clock, sim.tick)
  end
  --- Runs the app minute by minute (as its one-second timer would, minute steps are enough to see every minute).
  function sim.run(minutes) for _ = 1, minutes do sim.advance(60) end end
  function sim.sent(topic)
    local out = {}
    for _, p in ipairs(sim.published) do if p.topic == topic then out[#out + 1] = p.payload.value end end
    return out
  end
  function sim.status() return sim.latestStatus end
  function sim.start() env.onStart() end
  function sim.clear() sim.published = {} end
  return M, env, sim
end

return S
