# Schemaläggare (IoT Open edge app)

An IoT Open edge app that runs schedules on the gateway: in local time with summer and winter time, and also
without internet. The schedules are IoT Open's own (`/api/v2/schedule`), with the executor `automateit`. They are made
in the schedule widget of [IoT Open Dashboard](https://github.com/automateit-se/iotopen-dashboard), or in IoT Open.

Technical names (metadata keys, topics) are in English; the settings form and the texts shown are in Swedish.

## Why

IoT Open runs schedules with two executors of its own:

| Executor | Runs | Time | Without internet |
|---|---|---|---|
| `server` | in IoT Open's backend | **UTC**: 07:00 becomes 08:00 in winter and 09:00 in summer (Sweden) | no |
| `edge_client` | on some hardware gateways (e.g. Genexis) | the gateway's | yes |
| `automateit` (this app) | on any edge client that runs edge apps, also the Docker and Linux ones | the installation's local time, summer and winter time included | yes |

The Docker and Linux edge clients do not run `edge_client` schedules, and `server` keeps no summer time. Tested
against IoT Open: a `server` schedule at hour 12 ran at 12:00 UTC (13:00 in Sweden), and any executor name is
accepted.

## What it does

- Reads the installation's schedules with executor `automateit` and keeps a copy on the gateway. They are read again
  when IoT Open says they changed (`evt/schedule/updated`, sent within a second of a schedule being created, changed
  or removed), and once when the connection to IoT Open comes back, since events sent while the gateway was offline
  are not kept. Nothing is polled. Without an answer, the copy is used.
- Runs them in the chosen time zone. A schedule at 02:30 on the night summer time starts (when 02:00-02:59 does not
  exist) runs at 03:00, and on the night it ends (when 02:00-02:59 happens twice) it runs once.
- Publishes `{"value": <value>, "msg": "Schema", "timestamp": <unix time>}` on the schedule's topic on the edge
  client's broker. The bridge carries `set/` topics on to IoT Open, so the value is in the log, and the dashboard can
  show whether the device confirmed it.
- **Restores** the state: when the app starts, when the time becomes known, and when a topic's schedules change, every
  topic gets the value that applies now (the latest schedule before now, looking back a week). After a power cut the
  heating is at the day temperature at noon, not at what it was when the power went. Turn it off with *Återställ
  läget*.
- After a stall of a few minutes, what was missed runs late. After a longer gap (more than 15 minutes), the state is
  restored instead.

## The clock

A schedule run at the wrong time is worse than one not run, so the app only runs schedules while it can trust the
clock:

| The clock | Trusted |
|---|---|
| synced with NTP (`/run/systemd/timesync/synchronized`, systemd-timesyncd) | yes |
| set from a battery-backed clock (RTC) when the gateway started (`/sys/class/rtc/rtc0/hctosys` = 1), e.g. a Raspberry Pi 5 with the RTC battery | yes (*automatiskt*) |
| has run evenly since it was trusted (checked every second: a clock that goes back, or forward more than an hour, has jumped) | yes |
| not set (before 2026), or earlier than this app last saw it | no, until it is synced |
| neither: a gateway without RTC that restarted without internet | no, until it is synced |

While the time is not known, nothing runs, and the status says *Pausad, tiden är inte känd*. When the time becomes
known, the state is restored (above). *När klockan går att lita på* can require NTP, or trust any set clock.

Without RTC, `fake-hwclock` (Raspberry Pi OS) starts the clock at the time it was shut down: it looks right but is off
by however long the gateway was off. That is why a clock earlier than the app's last run, or one only set from
`fake-hwclock`, is not trusted. For gateways that may restart without internet, an RTC (the Raspberry Pi 5's own with
its battery, or a DS3231 module on older models) or an NTP server on the local network makes the time known at once.

### In Docker

The Docker edge client (`ghcr.io/iotopen/edge-client`) runs the app in a container, and a container does not run
systemd: **the host's NTP flag (`/run/systemd/timesync/`) is never seen there**. `/sys/class/rtc` is the host's,
read-only. What the app can trust then depends on where the container runs:

| Host | What the app sees | Result |
|---|---|---|
| A virtual machine (e.g. Proxmox, VMware), its host synced with NTP | the emulated CMOS clock (`rtc0`, `hctosys` = 1) | trusted at start (*Tiden kommer från gatewayens klocka (RTC)*), then *har gått jämnt*: works as it is |
| A computer with a battery-backed RTC (a Raspberry Pi 5 with its battery, a PC) | the RTC | works as it is |
| A computer without RTC (a Raspberry Pi 4 or older without an RTC module) | neither NTP nor RTC | **paused for good**, see below |

Without an RTC, either let the container see the NTP flag, by adding to the edge client's container (Docker
`-v`, or `volumes:` in Compose):

```
-v /run/systemd/timesync:/run/systemd/timesync:ro
```

(the host must use systemd-timesyncd; with chrony there is no such flag), or set *När klockan går att lita på* to
*Alltid, om klockan är ställd*: then a clock that has not been set (before 2026) still pauses, but one set wrongly by
`fake-hwclock` after a restart without internet does not.

To see what the app sees, run inside the edge client's container (its name is `iotopen-edge-<installation id>` when
it is run by App Management):

```
docker exec iotopen-edge-<installation id> sh -c 'ls -l /run/systemd/timesync/ /sys/class/rtc/ 2>&1; cat /sys/class/rtc/rtc0/hctosys 2>&1; date -u'
```

and `timedatectl status` on the host. *Gatewayens tid* in the dashboard's schedule widget shows the app's own view:
its clock, how far it is from yours, and why it trusts it.

## Status

The app creates one function, *Schemaläggare* (type `scheduler_status`, topic `obj/automateit/scheduler/status`),
and publishes on it, retained:

| Value | Text (state) | `msg`, e.g. |
|---|---|---|
| 0 | Igång | `Tiden är synkad (NTP) · 6 scheman · Europe/Stockholm` |
| 1 | Pausad, tiden är inte känd | `Väntar på att tiden synkas · 6 scheman · Europe/Stockholm` |
| 2 | Igång med sparade scheman | `… · IoT Open nås inte, sparade scheman används` |

The dashboard's schedule widget shows it.

## The gateway's time, on request

The dashboard's schedule widget can ask the app for its clock (*Gatewayens tid*). The question is any message on
`cmd/automateit/scheduler/time` (its `msg` is an id that the answer repeats); the answer comes at once on
`obj/automateit/scheduler/time`, not retained:

```json
{ "value": 1796063527.25, "timestamp": 1796063527,
  "msg": "<id>;Europe/Stockholm;60;0;1;synced;Tiden är synkad (NTP)" }
```

`value` is the gateway's clock in unix seconds with milliseconds, and `msg` is the id, the time zone, its offset from
UTC in minutes, summer time (1/0), whether the clock is trusted (1/0), how (`synced`, `rtc`, `continuing`, `manual`,
`unknown`) and that in words.

## Schedules

An IoT Open schedule is one value for one topic at one time (cron fields). On at 06:30 and off at 22:00 are two
schedules. The fields are read like cron: `*`, numbers, ranges (`1-5`), steps (`*/15`) and lists; day of week 0-7
(0 and 7 are Sunday), day of month 1-31, month 1-12. With both day of month and day of week set, either one is enough.
Schedules that cannot be read are skipped and logged. Only active schedules run.

```json
{ "active": true, "executor": "automateit", "minute": "30", "hour": "6", "day_of_week": "1-5",
  "day_of_month": "*", "month": "*", "topic": "set/obj/example/setpoint", "value": 21 }
```

## Settings

| Setting | Default | |
|---|---|---|
| *Tidszon* | Automatiskt | the edge client's (`timezone` in `/etc/iot-open/iotopen.json`), else Europe/Stockholm. Zones with the EU's summer time rules, and UTC |
| *När klockan går att lita på* | NTP or RTC | or only NTP, or always (when set) |
| *Återställ läget* | Ja | |

## Files

The app keeps `schedules.json` (the latest schedules read) and `clock.json` (the latest trusted time) in
`/var/lib/iot-open/edge/scheduler/<app id>/`.

## Tests

```
lua5.3 tests/test_app.lua
```

The tests run `app.lua` in a simulated edge client (`tests/sim.lua`): time zones and summer time, cron fields, the
night summer and winter time start, a stall, the clock (NTP, RTC, not set, earlier than the last run), the saved copy
without IoT Open, restoring, and the answer about the gateway's time. All ids and topics in them are made up.

## License

MIT
