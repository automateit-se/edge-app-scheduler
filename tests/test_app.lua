-- Tests for app.lua without an edge client: run with `lua5.3 tests/test_app.lua` from the repository root.
-- All ids and topics are made up.

local failures, count = 0, 0
local function check(name, fn)
  count = count + 1
  local ok, err = pcall(fn)
  if ok then print("ok   " .. name) else failures = failures + 1 print("FAIL " .. name .. ": " .. tostring(err)) end
end
local function eq(a, b, what)
  if a ~= b then error(string.format("%s: expected %s, got %s", what or "value", tostring(b), tostring(a)), 2) end
end
local function same(a, b, what) eq(table.concat(a, ","), table.concat(b, ","), what) end

local S = dofile("tests/sim.lua")
local M = select(1, S.load_app())

local SYNCED = { ["/run/systemd/timesync/synchronized"] = "", ["/etc/iot-open/iotopen.json"] = '{"timezone":"Europe/Stockholm","client_id":2642}' }
local TOPIC = "set/obj/test/setpoint"
local function sched(id, fields, value, extra)
  local s = { id = id, active = true, executor = "automateit", topic = TOPIC, value = value, minute = "0", hour = "*",
    day_of_month = "*", month = "*", day_of_week = "*" }
  for k, v in pairs(fields) do s[k] = v end
  for k, v in pairs(extra or {}) do s[k] = v end
  return s
end
-- Stockholm local time to unix time, winter (+1) or summer (+2)
local function stockholm(y, mo, d, h, mi, summer) return M.utc(y, mo, d, h, mi) - (summer and 7200 or 3600) end

-- ---- time and zones ------------------------------------------------------------------------------------------------

check("UTC dates and the last Sunday of a month", function()
  eq(M.utc(1970, 1, 1, 0, 0), 0)
  eq(M.utc(2026, 12, 2, 4, 58), os.time({ year = 2026, month = 12, day = 2, hour = 4, min = 58, isdst = false }) - (os.time({ year = 1970, month = 1, day = 1, hour = 0, isdst = false })))
  eq(M.lastSunday(2026, 3), 29) eq(M.lastSunday(2026, 10), 25) eq(M.lastSunday(2027, 3), 28) eq(M.lastSunday(2027, 10), 31)
end)

check("Stockholm: +1 in winter, +2 in summer, switching at 01:00 UTC", function()
  eq(M.offset("Europe/Stockholm", M.utc(2026, 12, 2, 12, 0)), 60)
  eq(M.offset("Europe/Stockholm", M.utc(2026, 7, 1, 12, 0)), 120)
  eq(M.offset("Europe/Stockholm", M.utc(2027, 3, 28, 0, 59)), 60)
  eq(M.offset("Europe/Stockholm", M.utc(2027, 3, 28, 1, 0)), 120)
  eq(M.offset("Europe/Stockholm", M.utc(2026, 10, 25, 0, 59)), 120)
  eq(M.offset("Europe/Stockholm", M.utc(2026, 10, 25, 1, 0)), 60)
  eq(M.offset("Europe/Helsinki", M.utc(2026, 7, 1, 12, 0)), 180)
  eq(M.offset("UTC", M.utc(2026, 7, 1, 12, 0)), 0)
  eq(M.offset("Mars/Olympus", M.utc(2026, 7, 1, 12, 0)), 0, "unknown zone")
end)

check("local fields: Wednesday 06:30 in Stockholm", function()
  local f = M.fields(M.localMinute("Europe/Stockholm", stockholm(2026, 12, 2, 6, 30)))
  eq(f.hour, 6) eq(f.min, 30) eq(f.dow, 3) eq(f.day, 2) eq(f.month, 12)
end)

-- ---- cron fields ---------------------------------------------------------------------------------------------------

check("cron fields: *, numbers, ranges, steps, lists; nil when unreadable", function()
  eq(M.field("*", 0, 59), false) eq(M.field(nil, 0, 59), false)
  local s = M.field("1,3-5,*/20", 0, 59)
  for _, n in ipairs({ 0, 1, 3, 4, 5, 20, 40 }) do eq(s[n], true, "has " .. n) end
  eq(s[2], nil)
  local odd = M.field("1-5/2", 0, 6)
  eq(odd[1] and odd[3] and odd[5] and not odd[2] or false, true)
  eq(M.field("60", 0, 59), nil) eq(M.field("a", 0, 59), nil) eq(M.field("5-1", 0, 59), nil) eq(M.field("*/0", 0, 59), nil)
end)

check("compile: client id dropped from the topic, Sunday is 0 and 7, bad schedules refused", function()
  local c = M.compile(sched(1, { topic = "2642/set/obj/x", day_of_week = "7" }, 21))
  eq(c.topic, "set/obj/x") eq(c.dow[0], true)
  eq(M.compile(sched(1, { active = false }, 1)), nil)
  eq(select(2, M.compile(sched(1, { topic = "set/#" }, 1))), "topic")
  eq(select(2, M.compile(sched(1, {}, "på"))), "value")
  eq(select(2, M.compile(sched(1, { hour = "25" }, 1))), "hour")
end)

check("cron: day of month and day of week, either is enough when both are set", function()
  local c = M.compile(sched(1, { minute = "0", hour = "12", day_of_month = "1", day_of_week = "1" }, 1))
  eq(M.matches(c, { min = 0, hour = 12, day = 1, month = 5, dow = 4 }), true, "the 1st")
  eq(M.matches(c, { min = 0, hour = 12, day = 9, month = 5, dow = 1 }), true, "a Monday")
  eq(M.matches(c, { min = 0, hour = 12, day = 9, month = 5, dow = 4 }), false)
end)

-- ---- running -------------------------------------------------------------------------------------------------------

local WEEKDAYS = sched(10, { minute = "30", hour = "6", day_of_week = "1-5" }, 21)
local NIGHT = sched(11, { minute = "0", hour = "22", day_of_week = "*" }, 18)

check("runs at 06:30 local time on a weekday, once, in the edge client's zone", function()
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 6, 27), files = SYNCED, schedules = { WEEKDAYS, NIGHT } })
  sim.start()
  sim.clear()
  sim.run(5)
  same(sim.sent(TOPIC), { 21 })
  eq(sim.published[1].payload.msg, "Schema")
  eq(sim.status().payload.value, 0) eq(sim.status().retain, true)
end)

check("only the app's own executor is run", function()
  local other = sched(12, { minute = "*" }, 5, { executor = "server" })
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 6, 27), files = SYNCED, schedules = { other } })
  sim.start()
  sim.clear()
  sim.run(3)
  same(sim.sent(TOPIC), {})
end)

check("summer time: 02:30 is skipped by the clock, so it runs at 03:00, once", function()
  local at = sched(13, { minute = "30", hour = "2" }, 7)
  local _, _, sim = S.load_app({ now = M.utc(2027, 3, 28, 0, 50), files = SYNCED, schedules = { at }, cfg = { restore = "off" } })
  sim.start()
  sim.clear()
  local when = {}
  for _ = 1, 30 do
    sim.advance(60)
    if #sim.sent(TOPIC) > #when then when[#when + 1] = os.date("!%H:%M", sim.clock) end
  end
  same(when, { "01:00" }, "UTC time it ran (03:00 local)")
end)

check("winter time: 02:30 happens twice, but runs once", function()
  local at = sched(14, { minute = "30", hour = "2" }, 7)
  local _, _, sim = S.load_app({ now = M.utc(2026, 10, 25, 0, 20), files = SYNCED, schedules = { at }, cfg = { restore = "off" } })
  sim.start()
  sim.clear()
  sim.run(90)
  same(sim.sent(TOPIC), { 7 })
end)

check("a short stall is caught up, a long one restores the value that applies", function()
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 6, 25), files = SYNCED, schedules = { WEEKDAYS, NIGHT } })
  sim.start()
  sim.clear()
  sim.advance(10 * 60) -- 06:35: 06:30 was missed by 5 minutes
  same(sim.sent(TOPIC), { 21 }, "caught up")
  sim.clear()
  sim.advance(16 * 3600) -- 22:35: far too late for 22:00 to run as such, the state now is 18
  same(sim.sent(TOPIC), { 18 }, "restored")
end)

-- ---- the clock -----------------------------------------------------------------------------------------------------

check("no RTC and not synced: paused, then restored when the time is synced", function()
  local files = { ["/etc/iot-open/iotopen.json"] = '{"timezone":"Europe/Stockholm"}' }
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 7, 0), files = files, schedules = { WEEKDAYS, NIGHT } })
  sim.start()
  sim.run(3)
  same(sim.sent(TOPIC), {}, "nothing while the time is not known")
  eq(sim.status().payload.value, 1)
  assert(sim.status().payload.msg:find("Väntar på att tiden synkas"), sim.status().payload.msg)
  files["/run/systemd/timesync/synchronized"] = ""
  sim.advance(1)
  same(sim.sent(TOPIC), { 21 }, "06:30 is the latest: 21 applies")
  eq(sim.status().payload.value, 0)
end)

check("an RTC set the clock at boot: trusted at start, and the value that applies is sent", function()
  local files = { ["/sys/class/rtc/rtc0/hctosys"] = "1\n" }
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 23, 0), files = files, schedules = { WEEKDAYS, NIGHT } })
  sim.start()
  same(sim.sent(TOPIC), { 18 })
  assert(sim.status().payload.msg:find("RTC"), sim.status().payload.msg)
end)

check("a clock that is not set, or earlier than the last run, is not trusted before it is synced", function()
  local files = { ["/sys/class/rtc/rtc0/hctosys"] = "1" }
  local _, _, sim = S.load_app({ now = 86400 * 3, files = files, schedules = { WEEKDAYS } })
  sim.start()
  eq(sim.status().payload.value, 1, "1970")
  -- a run that saved a later time than the clock now says (no RTC battery, restarted offline)
  local dir = os.tmpname()
  os.remove(dir)
  os.execute("mkdir -p '" .. dir .. "'")
  local f = io.open(dir .. "/clock.json", "w") f:write('{"time":' .. stockholm(2026, 12, 3, 12, 0) .. '}') f:close()
  local _, _, sim2 = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = files, schedules = { WEEKDAYS }, dir = dir })
  sim2.start()
  eq(sim2.status().payload.value, 1, "before the last run")
  files["/run/systemd/timesync/synchronized"] = ""
  sim2.advance(1)
  eq(sim2.status().payload.value, 0, "synced")
end)

check("clock = ntp waits for NTP even with an RTC; clock = always trusts any set clock", function()
  local rtc = { ["/sys/class/rtc/rtc0/hctosys"] = "1" }
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = rtc, schedules = { WEEKDAYS }, cfg = { clock = "ntp" } })
  sim.start()
  eq(sim.status().payload.value, 1)
  local _, _, sim2 = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = {}, schedules = { WEEKDAYS }, cfg = { clock = "always" } })
  sim2.start()
  eq(sim2.status().payload.value, 0)
end)

-- ---- schedules from IoT Open ---------------------------------------------------------------------------------------

check("without IoT Open, the saved copy is used and the status says so", function()
  local dir = os.tmpname()
  os.remove(dir)
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 6, 0), files = SYNCED, schedules = { WEEKDAYS }, dir = dir })
  sim.start()
  local _, _, sim2 = S.load_app({ now = stockholm(2026, 12, 2, 6, 27), files = SYNCED, schedules = function() error("no connection") end, dir = dir })
  sim2.start()
  sim2.clear()
  sim2.run(5)
  same(sim2.sent(TOPIC), { 21 })
  eq(sim2.status().payload.value, 2)
  assert(sim2.status().payload.msg:find("sparade scheman"), sim2.status().payload.msg)
end)

check("a changed schedule restores its topic only; an unchanged reload sends nothing", function()
  local other = sched(20, { topic = "set/obj/test/lamp", minute = "0", hour = "18" }, 1)
  local list = { WEEKDAYS, NIGHT, other }
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 19, 0), files = SYNCED, schedules = list })
  sim.start()
  sim.clear()
  sim.handlers["evt/schedule/updated"]("evt/schedule/updated", "{}")
  eq(#sim.published, 0, "nothing: no value and no new status")
  list[1] = sched(10, { minute = "30", hour = "6", day_of_week = "1-5" }, 22)
  list[2] = sched(11, { minute = "0", hour = "18", day_of_week = "*" }, 19)
  sim.clear()
  sim.handlers["evt/schedule/updated"]("evt/schedule/updated", "{}")
  same(sim.sent(TOPIC), { 19 }, "18:00 is now the latest for the set point")
  same(sim.sent("set/obj/test/lamp"), {}, "the lamp's schedule did not change")
end)

check("restore = off: nothing is sent at start", function()
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = SYNCED, schedules = { WEEKDAYS }, cfg = { restore = "off" } })
  sim.start()
  same(sim.sent(TOPIC), {})
end)

check("the status function is created once, with its states", function()
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = SYNCED, schedules = {} })
  sim.start()
  sim.handlers["evt/schedule/updated"]("evt/schedule/updated", "{}")
  eq(#sim.fns, 1)
  eq(sim.fns[1].type, "scheduler_status") eq(sim.fns[1].meta.topic_read, "obj/automateit/scheduler/status")
  eq(sim.fns[1].meta.state_paused, "1")
  eq(sim.api[1], "GET /api/v2/schedule/1001?executor=automateit")
end)

check("the gateway's time on request: the clock, the zone, summer time and the trust", function()
  local _, _, sim = S.load_app({ now = M.utc(2026, 7, 1, 10, 0), files = SYNCED, schedules = {} })
  sim.start()
  sim.clear()
  sim.handlers["cmd/automateit/scheduler/time"]("cmd/automateit/scheduler/time", '{"value":1,"msg":"q7;x"}')
  local a = sim.published[#sim.published]
  eq(a.topic, "obj/automateit/scheduler/time")
  eq(a.retain, false)
  eq(a.payload.value, M.utc(2026, 7, 1, 10, 0) + 0.25, "milliseconds")
  eq(a.payload.msg, "q7x;Europe/Stockholm;120;1;1;synced;Tiden är synkad (NTP)")
  -- winter, the time not known
  local _, _, sim2 = S.load_app({ now = M.utc(2026, 12, 2, 10, 0), files = {}, schedules = {} })
  sim2.start()
  sim2.handlers["cmd/automateit/scheduler/time"]("cmd/automateit/scheduler/time", "{}")
  local b = sim2.published[#sim2.published].payload.msg
  eq(b, ";Europe/Stockholm;60;0;0;unknown;Väntar på att tiden synkas")
end)

check("exact time: edge:time() in milliseconds, seconds or anything else", function()
  local now = 1796064861
  eq(M.exactTime(now, now * 1000 + 250), now + 0.25, "milliseconds")
  eq(M.exactTime(now, now + 0.25), now + 0.25, "seconds (seen on a gateway)")
  eq(M.exactTime(now, (now + 0.5) * 1000000), now + 0.5, "microseconds")
  eq(M.exactTime(now, 12345), now, "something else: os.time()")
  eq(M.exactTime(now, "x"), now)
end)

check("the gateway's time when edge:time() gives seconds", function()
  local _, env, sim = S.load_app({ now = M.utc(2026, 12, 2, 18, 54), files = SYNCED, schedules = {} })
  env.edge.time = function() return sim.clock + 0.5 end
  sim.start()
  sim.handlers["cmd/automateit/scheduler/time"]("cmd/automateit/scheduler/time", '{"msg":"q"}')
  eq(sim.published[#sim.published].payload.value, M.utc(2026, 12, 2, 18, 54) + 0.5)
end)

check("at start the status is reported once the clock is checked: no paused before running", function()
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = SYNCED, schedules = { WEEKDAYS } })
  sim.start()
  local values, stamps = {}, {}
  for _, p in ipairs(sim.published) do
    if p.topic == "obj/automateit/scheduler/status" then values[#values + 1] = p.payload.value stamps[#stamps + 1] = p.payload.timestamp end
  end
  same(values, { 0 }, "one report, running")
  -- a later change within the same second gets the next second, so IoT Open keeps it
  sim.schedules = function() error("no connection") end
  sim.handlers["evt/schedule/updated"]("evt/schedule/updated", "{}")
  eq(sim.status().payload.value, 2)
  eq(sim.status().payload.timestamp, stamps[1] + 1)
  -- nothing new to say: nothing is sent
  local n = #sim.published
  sim.advance(1)
  eq(#sim.published, n)
end)

check("a clock that jumps back, without NTP, is not trusted any more", function()
  local files = { ["/run/systemd/timesync/synchronized"] = "" }
  local _, _, sim = S.load_app({ now = stockholm(2026, 12, 2, 12, 0), files = files, schedules = { WEEKDAYS } })
  sim.start()
  eq(sim.status().payload.value, 0)
  files["/run/systemd/timesync/synchronized"] = nil
  sim.advance(1)
  eq(sim.status().payload.value, 0, "continuing")
  sim.advance(-600)
  eq(sim.status().payload.value, 1, "went back 10 minutes")
end)

print(string.format("%d tests, %d failed", count, failures))
os.exit(failures == 0 and 0 or 1)
