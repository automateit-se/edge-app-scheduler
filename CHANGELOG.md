# Changelog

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
