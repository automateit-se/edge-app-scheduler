# Changelog

## 0.2.1

- The gateway's time on request was a thousand times too small on gateways where `edge:time()` gives seconds (it is
  documented as milliseconds): the dashboard showed a difference of some 57 years. The clock is now `os.time()`, with
  milliseconds from `edge:time()` only when it agrees
- At start the status said *Pausad* for a moment before the clock had been checked, and IoT Open kept that report
  because the next one had the same timestamp. The status is now reported once the schedules are read and the clock is
  checked, only when it changes, and never twice with the same second
- Whether the clock runs evenly no longer uses `edge:tick()`: a clock that goes back, or forward more than an hour,
  between the app's one-second steps has jumped

## 0.2.0

- Answers a question about its time on `cmd/automateit/scheduler/time`, on `obj/automateit/scheduler/time`: the clock
  with milliseconds, the time zone and offset, summer time, and whether and why the clock is trusted (for the
  dashboard's *Gatewayens tid*)

## 0.1.0

- Runs IoT Open schedules with the executor `automateit` on the edge client, in local time with the EU's summer and
  winter time rules, from a copy kept on the gateway, read again on `evt/schedule/updated` and when the connection
  to IoT Open comes back (no polling)
- Pauses while the clock cannot be trusted (not synced, no RTC, set before the last run), and restores the value that
  applies when the time becomes known, at start, and when a topic's schedules change
- Status function *Schemaläggare* (type `scheduler_status`) for the dashboard's schedule widget
