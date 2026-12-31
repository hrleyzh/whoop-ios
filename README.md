# WHOOP iOS

An unofficial, offline-first iPhone client for a WHOOP 5 you own. It talks to
the strap over Bluetooth, keeps every packet on your phone, and computes sleep,
recovery, and strain locally, with no membership required.

<img src="docs/images/dashboard.png" alt="Dashboard with synthetic demo data" width="300">

*Screenshot uses synthetic demo data.*

## What it does

- Pairs with a WHOOP 5 and collects heart rate, R–R intervals, and motion in
  the background.
- Stores raw packets and derived metrics in an on-device SQLite database.
- Shows Sleep, Recovery, Strain, Steps, sleep duration, and RHR with
  full-history charts. HRV is still collected, stored, and used by Recovery;
  its chart is hidden from the dashboard.
- Optionally imports your past WHOOP history so charts start full.
- Optionally replicates an encrypted backup to a backend you control.

## Quick start

Try the UI in the simulator with fake data:

```bash
brew bundle --file Brewfile
xcodegen generate
open Whoop.xcodeproj   # Run the "Whoop" scheme with WHOOP_DEMO_DATA=1
```

To run it on your own phone with your own strap and history, follow
**[setup](docs/setup.md)**.

## Docs

| Doc | For |
| --- | --- |
| [Setup](docs/setup.md) | Signing, installing, and importing your history |
| [Architecture](docs/architecture.md) | How the collector, store, and UI fit together |
| [Testing](docs/testing.md) | Local gates and CI |
| [Data migration](docs/whoop-data-migration.md) | Full export, archive, and model pipeline |
| [Operator runbook](docs/operator.md) | Shipping and backups for a live install |
| [History](docs/history.md) | Development log |
| [Contributing](CONTRIBUTING.md) | Code rules |

## Status

Personal project, used daily. Sleep staging and recovery models are versioned
local approximations, not WHOOP's algorithms.

WHOOP is a trademark of WHOOP, Inc. This project is not affiliated with or
endorsed by WHOOP, Inc. The protocol layer uses independently implementable
facts; NOOP's PolyForm Noncommercial license applies to any code borrowed from
it.

## Kap: sleep and alarm

The phone uploads to Convex (`https://festive-sheep-405.convex.site`) on its
web sync: right away when the alarm report or the asleep flag changes, within a
minute for new sleeps or day numbers, otherwise at most every 15 minutes. In
the background it only runs when the strap wakes the app (about every 15
minutes while connected). All times are Unix milliseconds. A key that is
missing means "none".

### Sleeps

`GET /v1/web/dashboard` (read token) → `activities[]` with `kind` `"sleep"` or
`"nap"`:

| Field | Meaning |
|---|---|
| `entryId` | `whoop-sleep-YYYY-MM-DD` for the strap-detected main sleep of that day. Corrections and the night in progress replace the same id. Hand-logged sleeps and naps use the log entry's UUID. |
| `kind` | `"sleep"` or `"nap"`. Naps are only known when logged by hand; the app does not detect naps from the strap. |
| `start`, `end` | Start and end of the sleep. `end` is always present for sleeps. |
| `sleepScore` | Sleep %, when scored. |

Sleeps before 2026-10-13 come from the account export and have other ids.

### Asleep now

`GET /v1/web/dashboard` → `status`:

| Field | Meaning |
|---|---|
| `asleep` | `true` only when the newest strap sample, at most 30 minutes old, says asleep. Missing before the first check. |
| `asleepSince` | Start of the current sleep while `asleep`: the night in progress, or the first sample seen asleep. |
| `sleepCheckedAt` | When the phone last ran the check. |
| `sleepDataThrough` | Time of the newest strap sample that check saw. The strap hands data over about every 15 minutes, so this lags. |
| `syncedAt` | When the phone last uploaded. |

### Alarm

`POST /v1/alarm` with `Authorization: Bearer <alarm token>`. Only the alarm
token can set an alarm; the read token gets 401.

```json
{"at": 1797066000000}   // one alarm at this time, 1 minute to 8 days ahead
{"at": null}            // withdraw the outside alarm
```

Each call replaces the previous request and returns `{request: {requestId, at,
requestedAt}, state: "notDelivered", onStrap: false}`.

`GET /v1/alarm` (alarm token or read token):

| Field | Meaning |
|---|---|
| `request` | The current outside request, or `null`. |
| `state` | `none`, `notDelivered` (the phone has not picked this request up yet), `waiting` (the phone has it but the strap has not acknowledged it), `applied`, `superseded` (he changed his alarm on the phone after the request), `passed` (its time is over) or `cleared` (`at: null`). |
| `onStrap` | `true` only when `state` is `applied`: the phone reported, for this exact `requestId`, that the strap acknowledged this exact time. |
| `strap` | What the strap last acknowledged: `at` (missing = no alarm), `source` (`outside` or `phone`), `requestId`, `since` (first acknowledgement of this value), `checkedAt` (latest acknowledgement). `null` when nothing is known yet. |
| `phone` | His own daily alarm: `enabled`, `hour`, `minute`, `updatedAt` (when he last changed it). |
| `lastError`, `lastErrorAt` | The strap refused the last alarm write. |
| `phoneSyncedAt`, `connected` | When the phone last uploaded, and whether the strap was connected then. |

The same report is in the dashboard's `status.alarm` (`request.state` there
lacks `notDelivered`, since it only knows requests the phone has seen).

Rules:

- The phone picks a request up from its next sync reply, usually within about 15 minutes while the strap is connected. Nothing reaches the strap while the strap is disconnected.
- The strap holds one alarm. An outside alarm takes its place only until 2 minutes after it rings; then his daily alarm is put back. An outside request never changes his daily setting.
- A change he makes on the phone after a request wins over that request (`superseded`).
- `applied` means the strap acknowledged the Bluetooth write of that exact alarm. The app does not yet read the alarm back from the strap or see it ring. If the strap loses power, it may lose the alarm without the app knowing; `checkedAt` shows how recent the acknowledgement is. The app re-sends the alarm on every connect.

The alarm token is in this Mac's Keychain (`security find-generic-password -s
whoop.web -a alarm-token -w`). Convex keeps only its SHA-256 in
`WHOOP_ALARM_TOKEN_SHA256`.
