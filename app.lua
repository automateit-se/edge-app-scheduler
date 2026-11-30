-- Schemaläggare: runs IoT Open schedules on the edge client, in local time and also without internet.
--
-- IoT Open keeps schedules (/api/v2/schedule/<installation>): a time in cron fields, a topic and a value. Its own
-- "server" executor runs them in the cloud, in UTC (no summer/winter time), and the Docker and Linux edge clients do
-- not run "edge_client" schedules at all. This app runs the schedules whose executor is "automateit":
--   - in the installation's local time, with the EU's summer time rules (02:00 stays 02:00 all year)
--   - from a copy on the gateway, so they run without internet; read again when IoT Open says they changed
--     (evt/schedule/updated), and when the connection comes back (events sent while offline are not kept)
--   - only while the clock can be trusted: a gateway without a battery-backed clock (RTC) that restarts without
--     internet does not know the time until it has synced, and a schedule run at the wrong time is worse than one
--     not run. When the time becomes known, every topic gets the value that applies now ("restore").
-- It reports what it does on a function of its own (type scheduler_status), which the dashboard's schedule widget
-- shows: 0 running, 1 paused (time not known), 2 running from the saved copy (IoT Open cannot be reached).

local M = {}
M.VERSION = "0.2.1"
M.EXECUTOR = "automateit"
local FLOOR = 1767225600 -- 2026-01-01: a clock before this has not been set
local STATUS_TOPIC = "obj/automateit/scheduler/status"
local STATUS_TYPE = "scheduler_status"
-- asking the gateway's time (the dashboard's schedule widget): a question on TIME_ASK, the answer on TIME_REPLY
local TIME_ASK = "cmd/automateit/scheduler/time"
local TIME_REPLY = "obj/automateit/scheduler/time"
local CATCH_UP = 15 -- minutes run late after a stall; a longer gap restores the state instead
local LOOK_BACK = 8 * 24 * 60 -- minutes searched for the value that applies now (a week and a day)

-- ---- settings ------------------------------------------------------------------------------------------------------

local function setting(name, default)
  local c = (type(cfg) == "table") and cfg or {}
  local v = c[name]
  if v == nil or v == "" then return default end
  return v
end

-- ---- time zones: standard offset in minutes, and whether the EU's summer time applies ------------------------------

M.ZONES = {
  UTC = { 0, false },
  ["Europe/London"] = { 0, true }, ["Europe/Dublin"] = { 0, true }, ["Europe/Lisbon"] = { 0, true },
  ["Europe/Stockholm"] = { 60, true }, ["Europe/Oslo"] = { 60, true }, ["Europe/Copenhagen"] = { 60, true },
  ["Europe/Berlin"] = { 60, true }, ["Europe/Amsterdam"] = { 60, true }, ["Europe/Brussels"] = { 60, true },
  ["Europe/Paris"] = { 60, true }, ["Europe/Madrid"] = { 60, true }, ["Europe/Rome"] = { 60, true },
  ["Europe/Vienna"] = { 60, true }, ["Europe/Zurich"] = { 60, true }, ["Europe/Warsaw"] = { 60, true },
  ["Europe/Prague"] = { 60, true },
  ["Europe/Helsinki"] = { 120, true }, ["Europe/Tallinn"] = { 120, true }, ["Europe/Riga"] = { 120, true },
  ["Europe/Vilnius"] = { 120, true }, ["Europe/Athens"] = { 120, true },
}

--- Unix time of a UTC date and time (no dependence on the gateway's own time zone).
function M.utc(y, mo, d, h, mi)
  local a = (14 - mo) // 12
  local yy, mm = y + 4800 - a, mo + 12 * a - 3
  local days = d + (153 * mm + 2) // 5 + 365 * yy + yy // 4 - yy // 100 + yy // 400 - 32045 - 2440588
  return days * 86400 + (h or 0) * 3600 + (mi or 0) * 60
end

--- Day of month of the last Sunday of a month.
function M.lastSunday(y, mo)
  local nextFirst = mo == 12 and M.utc(y + 1, 1, 1) or M.utc(y, mo + 1, 1)
  local last = nextFirst - 86400
  local wday = (last // 86400 + 4) % 7 -- 0 = Sunday (1970-01-01 was a Thursday)
  return tonumber(os.date("!%d", last - wday * 86400))
end

--- The zone's offset from UTC in minutes at unix time t. EU summer time: from 01:00 UTC on the last Sunday of March
--- to 01:00 UTC on the last Sunday of October.
function M.offset(zone, t)
  local z = M.ZONES[zone] or M.ZONES.UTC
  if not z[2] then return z[1] end
  local y = tonumber(os.date("!%Y", t))
  local from = M.utc(y, 3, M.lastSunday(y, 3), 1)
  local to = M.utc(y, 10, M.lastSunday(y, 10), 1)
  return z[1] + ((t >= from and t < to) and 60 or 0)
end

--- Local minute number (minutes since 1970 on the local wall clock) at unix time t.
function M.localMinute(zone, t) return (t + M.offset(zone, t) * 60) // 60 end

--- The cron fields of a local minute number: { min, hour, day, month, dow } (dow 0 = Sunday).
function M.fields(L)
  local d = os.date("!*t", L * 60)
  return { min = d.min, hour = d.hour, day = d.day, month = d.month, dow = d.wday - 1 }
end

-- ---- cron fields ---------------------------------------------------------------------------------------------------

--- A cron field as a set { [n] = true }, or false for "any" (*), or nil when it cannot be read.
--- Supports *, n, a-b, */n, a-b/n and comma separated lists.
function M.field(s, lo, hi)
  s = tostring(s == nil and "*" or s):gsub("%s", "")
  if s == "" or s == "*" then return false end
  local set = {}
  for part in s:gmatch("[^,]+") do
    local range, step = part:match("^([^/]+)/(%d+)$")
    range, step = range or part, tonumber(step) or 1
    local a, b
    if range == "*" then a, b = lo, hi
    else
      a, b = range:match("^(%d+)%-(%d+)$")
      a, b = tonumber(a), tonumber(b)
      if not a then a = tonumber(range) b = a end
    end
    if not a or not b or step < 1 or a < lo or b > hi or a > b then return nil end
    for n = a, b, step do set[n] = true end
  end
  return set
end

--- A schedule from IoT Open, ready to match, or nil (and why) when it cannot be run.
function M.compile(s)
  if type(s) ~= "table" or not s.active or s.active == false then return nil, "inactive" end
  local topic = tostring(s.topic or ""):gsub("^%d+/", "")
  if topic == "" or topic:find("[#+]") then return nil, "topic" end
  if tonumber(s.value) == nil then return nil, "value" end
  local c = { id = s.id, topic = topic, value = tonumber(s.value),
    min = M.field(s.minute, 0, 59), hour = M.field(s.hour, 0, 23), day = M.field(s.day_of_month, 1, 31),
    month = M.field(s.month, 1, 12), dow = M.field(s.day_of_week, 0, 7) }
  for _, k in ipairs({ "min", "hour", "day", "month", "dow" }) do
    if c[k] == nil then return nil, k end
  end
  if c.dow and c.dow[7] then c.dow[0] = true end -- Sunday is 0 and 7
  return c
end

local function inSet(set, n) return set == false or set[n] == true end

--- Whether a compiled schedule runs at the local fields f. Like cron: with both day of month and day of week
--- restricted, either one matching is enough.
function M.matches(c, f)
  if not (inSet(c.min, f.min) and inSet(c.hour, f.hour) and inSet(c.month, f.month)) then return false end
  if c.day and c.dow then return inSet(c.day, f.day) or inSet(c.dow, f.dow) end
  return inSet(c.day, f.day) and inSet(c.dow, f.dow)
end

--- What runs in the local minute L: { { topic, value, id } }, in the order of the schedules.
function M.due(list, L)
  local f, out = M.fields(L), {}
  for _, c in ipairs(list) do if M.matches(c, f) then out[#out + 1] = c end end
  return out
end

--- The value that applies now per topic: the latest schedule before (or at) local minute L, looking back a week.
--- topics: only these (a set), or all. Returns { [topic] = { value, at = minute } }.
function M.current(list, L, topics)
  local want, left, out = {}, 0, {}
  for _, c in ipairs(list) do
    if (not topics or topics[c.topic]) and not want[c.topic] then want[c.topic] = true left = left + 1 end
  end
  for m = L, L - LOOK_BACK, -1 do
    if left == 0 then break end
    local f = nil
    for i = #list, 1, -1 do -- the later schedule wins within one minute
      local c = list[i]
      if want[c.topic] and not out[c.topic] then
        f = f or M.fields(m)
        if M.matches(c, f) then out[c.topic] = { value = c.value, at = m } left = left - 1 end
      end
    end
  end
  return out
end

-- ---- the clock -----------------------------------------------------------------------------------------------------

--- Whether the clock can be trusted, and why: ok, state ("synced", "rtc", "continuing", "manual", "unknown"), text.
--- ctx: { now, mode = "auto" | "ntp" | "always", synced (NTP says so), rtc (the clock was set from an RTC at boot),
--- trusted (it was trusted before in this run, and has run evenly since), saved (the latest time this app saved) }.
function M.clockState(ctx)
  if ctx.now < FLOOR then return false, "unknown", "Klockan är inte ställd (" .. os.date("!%Y-%m-%d", ctx.now) .. ")" end
  if ctx.mode == "always" then return true, "manual", "Klockan litas på enligt inställningen" end
  if ctx.synced then return true, "synced", "Tiden är synkad (NTP)" end
  -- earlier than this app saw it run: the clock is wrong (e.g. no RTC battery) until it is synced
  if ctx.saved and ctx.now < ctx.saved - 120 then
    return false, "unknown", "Klockan står före förra körningen, väntar på att tiden synkas"
  end
  if ctx.mode ~= "ntp" then
    if ctx.trusted then return true, "continuing", "Tiden har gått jämnt sedan den var känd" end
    if ctx.rtc then return true, "rtc", "Tiden kommer från gatewayens klocka (RTC)" end
  end
  return false, "unknown", "Väntar på att tiden synkas"
end

-- ---- the edge client -----------------------------------------------------------------------------------------------

local state = {
  zone = "UTC", iid = 0, dir = nil,
  list = {}, signature = {}, -- compiled schedules, and per topic what its schedules are (to see which changed)
  source = "none", -- "iotopen" (read now), "saved" (the copy on disk), "none"
  last = nil, -- the latest local minute processed
  trusted = false, clock = "unknown", clockText = "",
  t0 = nil, saved = nil, checked = false, reported = nil,
  statusFn = nil, sent = 0,
}
M.state = state

local function readfile(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local d = f:read("a")
  f:close()
  return d
end

local function writefile(p, data)
  local tmp = p .. ".tmp"
  local f = io.open(tmp, "wb")
  if not f then return false end
  f:write(data)
  f:close()
  return os.rename(tmp, p)
end

local function decode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, v = pcall(json.decode, json, s)
  return ok and v or nil
end

--- The clock now in unix seconds, with milliseconds when edge:time() gives them. Documented as milliseconds, it has
--- been seen giving seconds: whatever it gives is used only when it agrees with os.time() to within a few seconds.
function M.exactTime(now, e)
  now = now or os.time()
  if e == nil and edge and edge.time then e = edge:time() end
  e = tonumber(e)
  if not e then return now end
  for _, scale in ipairs({ 1000, 1, 1000000 }) do -- ms, s, us
    local t = e / scale
    if math.abs(t - now) < 5 then return t end
  end
  return now
end

--- Publishes a value on the edge client's broker; the bridge carries set/ topics on to IoT Open.
local function send(topic, value, now)
  mq:pub(topic, json:encode({ value = value, msg = "Schema", timestamp = now }), false, 0)
  state.sent = state.sent + 1
  log.i("%s = %s", topic, tostring(value))
end

--- The status function: found by its type, or created once.
local function statusFunction()
  if state.statusFn then return state.statusFn end
  local ok, list = pcall(lynx.getFunctions, { type = STATUS_TYPE })
  if ok and type(list) == "table" and list[1] then state.statusFn = list[1] return list[1] end
  local made
  ok, made = pcall(lynx.createFunction, {
    type = STATUS_TYPE, installation_id = state.iid,
    meta = { name = "Schemaläggare", topic_read = STATUS_TOPIC, ["scheduler.executor"] = M.EXECUTOR,
      state_running = "0", text_running = "Igång", state_paused = "1", text_paused = "Pausad, tiden är inte känd",
      state_offline = "2", text_offline = "Igång med sparade scheman" },
  })
  if ok and type(made) == "table" then state.statusFn = made end
  return state.statusFn
end

--- Reports what the app does: value 0/1/2 and a text, retained so the dashboard has it at once. Not before the clock
--- has been checked (a "paused" before that would be wrong), not when nothing changed, and never two reports with the
--- same second: IoT Open keeps the first of two values with the same timestamp.
function M.report(now)
  if not state.checked then return end
  local value = (not state.trusted) and 1 or (state.source ~= "iotopen" and 2 or 0)
  local count = #state.list
  local msg = string.format("%s · %d %s · %s", state.clockText, count, count == 1 and "schema" or "scheman", state.zone)
  if state.source == "saved" then msg = msg .. " · IoT Open nås inte, sparade scheman används" end
  if state.source == "none" then msg = msg .. " · inga scheman lästa än" end
  local last = state.reported
  if last and last.value == value and last.msg == msg then return end
  local ts = math.max(math.floor(now), last and last.ts + 1 or 0)
  pcall(statusFunction)
  mq:pub(STATUS_TOPIC, json:encode({ value = value, msg = msg, timestamp = ts }), true, 0)
  state.reported = { value = value, msg = msg, ts = ts }
end

--- Sends the value that applies now for the given topics (all when nil).
function M.restore(now, topics)
  if not state.trusted or setting("restore", "on") ~= "on" then return end
  local L = M.localMinute(state.zone, now)
  for topic, v in pairs(M.current(state.list, L, topics)) do send(topic, v.value, now) end
end

--- Uses a list of schedules from IoT Open (or the saved copy): the ones for this app's executor that can be run.
function M.use(raw, source, now)
  local list, sig = {}, {}
  for _, s in ipairs(type(raw) == "table" and raw or {}) do
    if s.executor == M.EXECUTOR then
      local c, why = M.compile(s)
      if c then
        list[#list + 1] = c
        sig[c.topic] = (sig[c.topic] or "") .. table.concat({ tostring(s.id), tostring(s.minute), tostring(s.hour),
          tostring(s.day_of_month), tostring(s.month), tostring(s.day_of_week), tostring(s.value) }, ";") .. "|"
      elseif why ~= "inactive" then
        log.e("schedule %s cannot be run (%s): %s %s", tostring(s.id), why, tostring(s.topic), tostring(s.value))
      end
    end
  end
  table.sort(list, function(a, b) return (tonumber(a.id) or 0) < (tonumber(b.id) or 0) end)
  -- the topics whose schedules changed get the value that applies now
  local changed = {}
  for t, v in pairs(sig) do if state.signature[t] ~= v then changed[t] = true end end
  state.list, state.signature, state.source = list, sig, source
  if next(changed) and state.last then M.restore(now, changed) end
end

--- Reads the schedules from IoT Open, and keeps a copy; with no answer, the copy is used.
function M.reload(now)
  local ok, res = pcall(lynx.apiCall, "GET", "/api/v2/schedule/" .. tostring(state.iid) .. "?executor=" .. M.EXECUTOR)
  if ok and type(res) == "table" and (res[1] ~= nil or next(res) == nil) then
    M.use(res, "iotopen", now)
    if state.dir then writefile(state.dir .. "/schedules.json", json:encode(res)) end
  else
    log.e("could not read the schedules from IoT Open: %s", tostring(res))
    if state.source == "none" and state.dir then
      local saved = decode(readfile(state.dir .. "/schedules.json"))
      if saved then M.use(saved, "saved", now) end
    elseif state.source == "iotopen" then
      state.source = "saved"
    end
  end
  M.report(now)
end

--- Checks the clock: when it becomes trusted, every topic gets the value that applies now.
function M.checkClock(now)
  local synced = readfile("/run/systemd/timesync/synchronized") ~= nil
  local rtc = (readfile("/sys/class/rtc/rtc0/hctosys") or ""):match("^%s*1") ~= nil
  -- this runs every second: a clock that went back, or forward more than an hour, has jumped (set by hand, or a
  -- long stall) and is not "continuing"; it is trusted again when synced. (edge:tick() is not used: its unit is not
  -- what the documentation says either.)
  local delta = state.t0 and now - state.t0
  local even = delta ~= nil and delta >= -2 and delta <= 3600
  local ok, why, text = M.clockState({ now = now, mode = setting("clock", "auto"), synced = synced, rtc = rtc,
    trusted = state.trusted and even, saved = state.saved })
  state.t0 = now
  local first = not state.checked
  state.checked = true
  local was = state.trusted
  state.trusted, state.clock, state.clockText = ok, why, text
  if ok and not was then
    log.i("time is known (%s): %s", why, os.date("!%Y-%m-%d %H:%M UTC", now))
    state.last, state.lastUtc = M.localMinute(state.zone, now), now // 60
    M.restore(now)
    M.report(now)
  elseif was and not ok then
    log.e("time is not known any more: %s", text)
    M.report(now)
  elseif first then
    log.i("time is not known yet: %s", text)
    M.report(now)
  elseif ok then
    M.report(now) -- e.g. synced -> continuing: the text changes
  end
end

--- Runs every second: the minutes that passed since the last run (a short stall is caught up, a long gap restores).
function M.step(now)
  M.checkClock(now)
  if not state.trusted then return end
  local L = M.localMinute(state.zone, now)
  local last = state.last or L
  -- the gap in real minutes (the local clock jumps an hour at summer and winter time)
  local gap = now // 60 - (state.lastUtc or now // 60)
  state.lastUtc = now // 60
  if gap > CATCH_UP then
    log.e("%d minutes passed without running: restoring the values that apply now", gap)
    state.last = L
    M.restore(now)
    return
  end
  -- summer time: the skipped hour's minutes run at 03:00; winter time: the repeated hour does not run twice
  for m = last + 1, L do
    for _, c in ipairs(M.due(state.list, m)) do send(c.topic, c.value, now) end
  end
  if L > last then state.last = L end
end

--- Answers a question about the gateway's time: value = the clock now (unix seconds, with milliseconds), msg =
--- "<question id>;<zone>;<offset minutes>;<summer time 1/0>;<trusted 1/0>;<clock state>;<clock text>". Not retained,
--- so an answer is always fresh.
function M.answerTime(payload, now)
  local d = decode(payload)
  local id = type(d) == "table" and tostring(d.msg or ""):gsub(";", "") or ""
  local whole = math.floor(now)
  local off = M.offset(state.zone, whole)
  local std = (M.ZONES[state.zone] or M.ZONES.UTC)[1]
  local msg = table.concat({ id, state.zone, tostring(off), off ~= std and "1" or "0", state.trusted and "1" or "0",
    state.clock, state.clockText }, ";")
  mq:pub(TIME_REPLY, json:encode({ value = now, msg = msg, timestamp = whole }), false, 0)
end

--- Keeps the latest time on disk: a clock that later goes back before it is not trusted.
function M.persist(now)
  if state.dir and state.trusted then writefile(state.dir .. "/clock.json", json:encode({ time = now })) end
end

function M.init(now)
  local iot = decode(readfile("/etc/iot-open/iotopen.json")) or {}
  state.iid = tonumber(app and app.installation_id) or tonumber(iot.installation_id) or 0
  local zone = setting("timezone", "auto")
  if zone == "auto" then zone = iot.timezone or "Europe/Stockholm" end
  if not M.ZONES[zone] then
    log.e("time zone %s is not known: Europe/Stockholm is used", tostring(zone))
    zone = "Europe/Stockholm"
  end
  state.zone = zone
  state.dir = SCHEDULER_DIR or ("/var/lib/iot-open/edge/scheduler/" .. tostring(app and app.id or "0"))
  os.execute("mkdir -p '" .. state.dir .. "'")
  local c = decode(readfile(state.dir .. "/clock.json"))
  state.saved = c and tonumber(c.time) or nil
  local saved = decode(readfile(state.dir .. "/schedules.json"))
  if saved then M.use(saved, "saved", now) end
end

--- Repeats fn every secs seconds (timer:after again each time).
local function every(secs, fn)
  local function run()
    timer:after(secs, run)
    local ok, err = pcall(fn)
    if not ok then log.e("%s", tostring(err)) end
  end
  timer:after(secs, run)
end

function onStart()
  local now = os.time()
  M.init(now)
  mq:sub(TIME_ASK, 0)
  mq:bind(TIME_ASK, function(_, payload)
    M.answerTime(payload, M.exactTime(os.time()))
  end)
  mq:sub("evt/schedule/updated", 0)
  mq:bind("evt/schedule/updated", function() M.reload(os.time()) end)
  -- the bridge to IoT Open: when it is back, what changed meanwhile is read
  local cid = tostring((decode(readfile("/etc/iot-open/iotopen.json")) or {}).client_id or "0")
  mq:sub(cid .. "/box/event/status", 0)
  mq:bind(cid .. "/box/event/status", function(_, payload)
    local d = decode(payload)
    local v = type(d) == "table" and d.value or tonumber(payload)
    if tonumber(v) == 1 then M.reload(os.time()) end
  end)
  -- the schedules first, then the clock: the status is reported once both are known (not "paused" or "saved" for a
  -- moment at start), and the restore uses the schedules just read
  M.reload(now)
  M.step(now)
  every(1, function() M.step(os.time()) end)
  every(300, function() M.persist(os.time()) end)
  log.i("scheduler %s started: executor %s, time zone %s, installation %d", M.VERSION, M.EXECUTOR, state.zone, state.iid)
end

function onExit() M.persist(os.time()) end

if SCHEDULER_TEST then return M end
