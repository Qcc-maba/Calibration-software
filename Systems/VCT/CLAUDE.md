# Systems/VCT — the VCT hardware server core

Claude Code loads this file when working under `Systems/VCT/`: sessions, discovery, the device tick,
identification, the WebSocket protocol and alerts. The instruments themselves — their BLs, the
loggers, the M-142 — are in `Systems/Hydra-Group/CLAUDE.md`. Build and test commands are in the root
`CLAUDE.md`. Skills: **`bringing-up-an-instrument`** and **`diagnosing-a-station`**.

## Running and testing it

App on `http://localhost:3000`, WebSocket on `ws://localhost:5001/ws/` (must match
`NEXT_PUBLIC_WEBSOCKET_URL` in `app\.env`).

`Run-VCT-Core-Coverage.ps1` gates on **line *and* branch** at 95%. Branch coverage sits at ~93% on
`master`, so the script exits non-zero even when every test passes — check the "Passed!" line before
believing the run failed, and don't attribute the gate failure to your own change without first
confirming with `git diff --numstat` that you touched a `VCT.Core` source file at all.

## VCT server architecture

The end-to-end pipeline (full diagram in `docs/architecture.md` §1):

```
device --RS232/TCP/Modbus--> IComLayer --> HardwareDeviceHost --> BaseSession --> IDeviceBL
                                              (parser, SN id)      (request queue)  (state machine)
                                                                                        |
                              WebSocket clients <-- ServerCore.BroadcastToWebSockets <---+
```

Points that are not obvious from any single file:

- **`BaseSession` runs one request at a time.** A timer dequeues a single `BaseRequest` per tick;
  a device reply is matched to whichever session is waiting. Adding a request does not send it.
- **`HardwareDeviceHost` owns one physical device** and routes parsed packets to its sessions.
  Device identity comes from the `*IDN?` reply, not from configuration.
- **Three settings files, three classes** — `VCT.json` (`VCTSettings`: tunnels, device timeouts,
  WebSocket prefix), `ComServerSettings.json` (`ComServerSettings`: which `IBLCore` modules to load
  by reflection, IP→master mapping), `HydraBL_Settings.json` (`HardwareBL_Settings`: per-device
  channels, rate, sensor, `Masters[]`).
- **Masters** are reference standards loaded from SQL via `CalibrationRepository.InitMasters`; they
  apply a correction curve to readings.
- Adding a device is a fixed recipe — follow `docs/architecture.md` §4 rather than improvising.

## Transport code

- **A query is detected by a `?` anywhere, not at the end.** `:MEASure:VPP? CHANnel1` is a query with
  an argument; checking `EndsWith("?")` means the reply is never read and the session stalls after one
  measurement. `VisaCom.IsQuery` / `GpibCom.IsQuery` (in `VCT.ComLayer`) scan for `?` anywhere — keep
  it that way.

## Settings files

- **Settings files must be written with `FileMode.Create`.** `OpenOrCreate` does not truncate, so
  saving a shorter file over a longer one leaves valid JSON followed by a garbage tail. Fixed in the
  three VCT settings classes; **`Libraries/Connectors/JSON/FileReadWrite.cs` still has it**, so
  anything using that helper inherits the bug.

## The session journal (MBA-1012)

Every logger scan is written to disk **before** it is broadcast: `VCT.Core/Journal/SessionJournal.cs`,
in `C:\ProgramData\MABA\Sessions\<sessionId>\` (`VCTSettings.SessionJournalRoot` overrides it - tests
must set it; `ServerCoreTests` calls `Start`). Design: Jira MBA-1012 comments 38694, 38696, 38697.

- `samples.jsonl` rows `[seq, loggerRef, epoch, loggerTime, pcTime, configVer, [raw], {flags}, crc]`;
  `events.jsonl` objects with a trailing `crc`; `session.json` is a snapshot rebuilt from events.
  One seq per session for both files. Values are **raw** (correction happens when serving, from the
  journaled `CertificateLoaded` rows). Flags: `D` disconnected, `M` missing from the reply.
- The BL calls `HardwareDeviceHost.JournalScanConfig / JournalClockOffset / JournalCertificate /
  JournalScan` (no-ops when `EventsBus.Journal` is null). The Hydra2 hook is `JournalEntry` in
  `BroadcastEntry`; the DAQ-9600's is `JournalSweep` in `Broadcast`.
- A ClockOffset with `newEpoch` is written at each init (`offsetSec` null until the clock is read),
  since the init re-sets the logger clock; duplicates are (logger, epoch, logger time not newer).
- An unfinished session from before a restart that is locked is retried every 30 s, up to 10 times;
  any other fault gives it up at once, and a new session starts. While no session is open, each host
  holds its records in memory (up to 5000) and writes them, in order, as soon as one opens. A crash
  inside that window loses them: accepted, the window is minutes and rare.
- A write failure or low disk never throws into a measurement loop; it is reported via
  `StorageProblem`. A link in place of the folder or its parent is refused; the installer gives
  `C:\ProgramData\MABA` its own ACL (SYSTEM/Administrators full, Users read).
- Readers must open the files with `FileShare.ReadWrite` - VCT keeps them open for appending.
- **Browsers fed from the journal (PR 3):** a browser sends `{"op":"Subscribe","session":...,"fromSeq":N}`
  (a JSON envelope: an object with a string `op` and no `CMD`; JSON-shaped `{"CMD":...}` lines stay on
  the old parser). `JournalFeed` gives it its own cursor and sends every reading after N as the usual
  LoggerData line plus `Seq` and `Session`; the plain broadcast then skips it for readings that are in
  the journal (`HardwarePacket.InJournal`). No journal = `{"op":"Subscribed","journal":false}`.
  Plain lines of a journaled reading carry `Seq`/`Session` too. A scan held while no session was open
  has no seq yet: it is stamped when held (`SessionJournal.HoldStamp`, kept as the row's 9th element)
  and both its plain line and its fed line carry `Held:"<stamp>"`, so the browser keys it by that.
- **Manual chamber readings (MBA-634, Jira 39082)** are browser events, not sample rows: `ManualReading
  {readingId, orderDetailsItemId, master, channel, point, time, value, units}` (an edit = a newer one with the
  same `readingId`) and `ManualReadingDeleted {readingId, orderDetailsItemId}`; `SessionState.ManualReadings`
  holds them as they stand. Before journaling one, `ServerCore.PrepareManualReading` loads the master's
  certificate once per session through `ServerCore.ManualCertificateSource` (the host registers
  `ManualMasterCertificates.Load`, ComServer.BL), journals it as `CertificateLoaded`, and writes `corrected`
  (`CorrectionMath.TemperatureTable`, as a logger reading), `correction` (`certificate` / `noCertificate` /
  `unavailable`), local `time` and `utc` into the data. `EventSaved` carries `readingId`, `corrected`,
  `correction`. They are not samples on purpose: the samples file is append-only with a per-logger
  duplicate rule, so typed times out of order and edits would be refused, and a sparse "manual logger"
  would show as power gaps.
  - They are journaled on one journal-wide ordered queue (`ServerCore.RunInEventQueue`; any other event, and GetSetup / GetEvents / GetSamples / ListSessions / ConfirmSamples, join it while it is busy - a per-connection queue lost the order on a reconnect), the certificate fetched beside it as the reading arrives (`PrefetchManualCertificate`), never on the client's
    message thread: a certificate may take up to 15 s to load, and an edit must not overtake its earlier
    version. Tests wait on `ServerCore.EventQueueOf(client)`. A retry (`HasBrowserEvent`) skips the lookup. A reading is written only in the session its certificate went into (`RecordBrowserEvent` expectedSession, `SessionChanged` = prepare again).
  - A session certificate that is not a table (a DAQ-9600 sensor's ITS-90 coefficients) is never overwritten;
    manual readings of that master stay uncorrected (`noCertificate`).
  - Copy to the database: `ManualReadingsConfirmed {session, upToSeq}` - for a closed session it goes into
    that folder's `confirmed.json` as `manualUpToSeq`; `DeleteRetiredSessions` waits for it.
    `GetEvents` with `closedSession` reads a closed session's events (answer `closed:true`), so the page can
    copy a session that closed before its readings were all in the database.
- **Sensors-table rows (MBA-1094)** typed on a station are browser events too: `SensorTableState
  {orderDetailsItemId, rows[], ...}` is one device's rows as they stand (a newer one replaces it). VCT only
  validates and journals it; the page's uploader delivers the latest state per device to
  `dbo.AssignMeasurmentPointsToOrderDetailsItemsV2` (delivery mode) and journals `SensorTablesConfirmed
  {session, upToSeq}` - for a closed session into its `confirmed.json` as `sensorTablesUpToSeq`.
  `SessionState.LastSensorTableSeq` / `SensorTablesConfirmedUpTo`; `DeleteRetiredSessions` waits for it.
- Served readings are rebuilt by `JournalReadingBuilder` with the certificate **journaled at that seq**,
  through `CorrectionMath` (BaseDAL) - the same function the live path calls. Change the correction
  there only, never in one path.
- The `Appended` handler runs inside the journal's lock: parse, keep, wake - never read the files or
  send from it. Lock order is journal then feed; nothing may take them the other way round.
- **Scans read back from a logger's memory (PR 4; the 2625A sequence is in
  `Systems/Hydra-Group/CLAUDE.md`)** are journaled with `HardwareDeviceHost.JournalStoredScan` under
  the configuration and clock epoch they were recorded in, so the journal's duplicate check skips what
  it already has. They are never broadcast; the feed sends them. One `StoredScansRecovered` event per
  read-back.
- The init's new clock epoch and configuration are journaled in `StartJournalEpoch`, just before
  `*RST` and under the read-back's lock - not in `OnCreateStates`, which runs before the read-back (and,
  when VCT starts, before the BL has its device).
- **Browser events (PR 5).** `{"op":"Event","id","type","data"}` journals one change the calibrator
  made; `id` is the browser's own and makes a retry safe (`SessionState.BrowserEvents`). Answered
  `EventSaved {id, seq, session}` or `EventRejected {id, error, retry}`; subscribed tabs get it back from
  the feed as `{"op":"Event", session, seq, id, type, pc, data}`. A browser may not write VCT's own
  types (`SessionJournal.VctEventTypes`) - add a new VCT-written type there. VCT reads only
  `LoggerSetup` / `LoggerRemoved` / `SensorRemoved` (`ValidateKnownBrowserEvent`); other types are kept
  as sent.
- **The session's setup is rebuilt from those** (`SessionState.Setup`: each logger's last `LoggerSetup`
  minus the removals - a `SensorRemoved` takes the sensor's channels off the logger too; nothing is
  deleted from the journal). `{"op":"GetSetup"}` returns it, with `hasSetup` (`SessionState.HasSetup`):
  true once any `LoggerSetup` was recorded, so an empty list after every logger was removed is not read
  as "never set up" - the app falls back to its own copy only then.
- **Reading back for a resume (5d).** `{"op":"GetEvents","types":[...],"fromSeq":N,"limit":N}` returns the
  open session's events of those types, without readings (`SessionJournal.ReadEvents`, events file only),
  paged: `{"op":"Events", session, events:[{seq,pc,type,id?,data}], more, lastSeq, restarted}`; later pages
  name the first page's `session`, and `restarted` true means it is no longer open and the answer starts the
  open one over. `Subscribe` with `fromTime` (station local time) sends the open session from its start but
  leaves out what was written before that time - readings by their time on the station clock, events by
  `pc` - then exactly one `{"op":"CaughtUp", session, seq}` before the first live line (right after
  `Subscribed` with seq 0 when the session is newer than the subscription). The page sends `fromSeq:-1` with
  it, so a VCT without `fromTime` gives it "from now", never the whole session; `fromTime` in `Subscribed`
  (its presence only, not its text) says this VCT honoured it.
- **A replayed reading keeps the sensors of its own time.** `JournalReadingBuilder` keeps each logger's
  channel labels by seq, from the `associations` of every `LoggerSetup` (its `sensors` when it has none),
  minus `SensorRemoved` / `LoggerRemoved`. A line written before the subscription goes out under those
  (`FeedReading.Labels`), so a sensor moved to another logger or channel keeps its history; a live line, or
  one with no setup in the journal yet, is labelled from the connection's associations as before.
- **It goes back per logger, as each is identified** (`HardwareDeviceHost.ApplyJournalOnIdentification`,
  called by the device timer before the BL starts or the link is set up again), found by serial through
  the session's `LoggerBound` - never for all loggers at VCT start, when none is identified: held side by
  side they cancel out, and a hold expires after 5 min. It is applied straight to the family `LoggerBound`
  recorded (`HardwareBL_Settings.RestoreFamilyConfig`), never routed by MABA id: routing falls back to the
  single live family, which by the second logger is the first logger's. Once per run; a session locked at start-up is
  checked when the logger's first record reaches it (then a re-init). A logger in
  `SessionState.RemovedLoggers` is held stopped instead. `LoggerRemoved` stops a connected logger, found
  by `LastKnownLoggerId` or the session's serial (`RequestStopScanning`, which reads back first).
- **Samples for the database (6a).** `{"op":"GetSamples","fromSeq":N,"limit":N,"session":"..."}` pages the open
  session's scans out ready to copy: `{"op":"Samples", session, scans:[{seq,logger,serial,time,utc,channels:[{ch,
  sensor,raw,value,units,flag}]}], skipped, skippedSeqs, more, lastSeq, restarted, db}`. `db` (6c-2) is the database the
  session began on, PROD / STAGE, null for a session begun before 6c-2; the page copies it only to that one.
  - `SessionJournal.ReadSamples` streams the samples file from the byte offset where the last page stopped and
    stops when the page is full: a long session is never read whole per page.
  - `JournalFeed.BuildSamples` builds them with the feed's builder, so each row gets the certificate, clock offset
    and labels of its own seq. Unlike the feed it keeps **every** channel: flagged (raw null, flag D/M) and
    uncorrectable (value null). A row it cannot build (no config, no time, no channel) is counted in `skipped`.
  - `logger` is the MABA id the session bound **as of that scan's seq** (a LoggerBound history per ref, so a
    logger named mid-session keeps one key per scan however often it is copied), else `<serial>@<station>` (every
    2625A says `FLUKE,2625A`), cut to the database's 64 characters; serial, sensor and units are cut to their
    columns too (one over-long field would refuse a whole chunk).
  - `utc`: a logger-clock scan is exact - its time comes from a ClockOffset entry, whose `pc` stamp carries the
    station's UTC offset then. A PC-timed scan (DAQ-9600) goes through `ServerCore.StationZone`; in the hour that
    repeats when the clocks go back it is placed after the logger's scan just before the page (the feed keeps a
    per-logger history by seq, so a retried or earlier page gets the same UTC). `time` is the station's wall clock
    of that UTC (a logger-clock time keeps a summer offset until it is measured again).
  - The feed's lock is taken per row, as for subscriptions: a page never holds up the writer.
  - `busy:true` = the feed is still reading the session's files, ask again.
  - The page copies them through `dbo.SaveCalibrationSamples` (database side:
    `database/procedures/dbo.CalibrationSamples.table.sql`).
- **Session end and retention (6c-1, Jira 38973).**
  - **A session closes:**
    - once every device with a cycle in it (browser `CycleState` minus `CycleDeleted`) has a browser `ReportSent`
      (`SessionState.AllCycleDevicesSent`, checked in `RecordBrowserEvent`), or
    - when no scan has been written for `IdleClose` (24 h; `CloseIfIdle`, run each minute by
      `ServerCore.JournalHousekeeping`).
    A device only opened in the wizard doesn't count, and a session with no cycle ends only when idle.
  - **The loggers carry over:** a rule-based close opens the next session at once, with its loggers
    (`WriteCarryLocked`). With no gap, no read, scan or setup can fall between the two sessions.
    - Carried, in order: `LoggerBound`, `ScanConfig` renumbered from 1, `ClockOffset` as a new epoch with
      `lastLoggerTime` (so a scan read back again is still a duplicate), `CertificateLoaded`, `LoggerSetup`,
      `LoggerRemoved` (which also carries `HasSetup`) and `ScanStopped`. Each is `carried:true`.
    - The reading builder treats a carried setup as in effect from the session's start: it has no stamp, so it counts by seq.
    - Without the carry, the scans of a logger that keeps going would have no config in the new session. It happens
      within one run only; a restart re-inits every logger.
    - The idle rule skips a session with no scan, so a carried session never ends empty.
    - A retry of a browser event saved in the session just closed (the `ReportSent` whose answer was lost) is
      answered from that session.
    - A new cycle uid makes its device unsent again. A `CycleDeleted` that leaves every remaining device sent ends the session too.
  - **A snapshot that isn't a complete closed one** (state open, or no `closedAt`) is rebuilt from `events.jsonl`
    (`ClosedSnapshot`), for any folder that isn't the open session.
  - **Closed sessions stay on disk.**
    - `{"op":"ListSessions"}` answers `{"op":"Sessions", open, sessions:[{session, closedAt, closeReason,
      lastSampleSeq, confirmedUpTo, db}]}`.
    - **Database (6c-2):** `SessionJournal.DatabaseTarget` (set by `StartJournal` from this run's connection,
      `StationDatabase.TargetOf`) goes into `SessionStarted.db`. A resumed session of another database - or of none,
      begun before 6c-2 - is closed (`CloseIfOtherDatabaseLocked`, both resume paths). `StationDatabase.Apply` (first
      thing in the ComServer's `Main`) re-points `REMOTE_DATABASE_URL` at `REMOTE_DATABASE_URL_STAGE` when
      `MABA_DB_TARGET=STAGE` - read from the machine environment when running as a service - on a test build.
    - `GetSamples` naming a closed session serves it with `closed:true` (its own builder, loaded once; every time
      is final).
    - `{"op":"ConfirmSamples", session, upToSeq}` stores how far it is copied in `confirmed.json`, which never goes
      down. A `SamplesConfirmed` event naming a session that has closed since goes there too.
  - **Deletion:** `DeleteRetiredSessions` (hourly, and at start) deletes a closed session once
    `confirmedUpTo >= lastSampleSeq` and it closed at least `ClosedSessionKeep` (7 days) ago. Read `session.json` and
    `confirmed.json` with `DateParseHandling.None`: `JObject.Parse` turns `closedAt` into a Date.
- After a VCT restart the session decides, at the first init of each host only: a logger whose last
  scan event is `ScanStopped` is kept stopped (`HardwareDeviceHost.ResumeJournaledStop`); every other
  logger is set up and scans again on its own, without waiting for a browser. An init that goes on to
  scan a logger the session marks stopped journals `ScanStarted` - and so does the first init when no
  session was open to ask (held until it reopens) - so the session always matches the logger.

## Alerts are a closed contract with the web app

`ServerCore.BuildAlertMessage` emits `CMD:"Alert"` lines that the app parses field by field. Two
properties of the app side decide what the server may send, and both fail silently:

- **`AlertType` is a closed union.** The app declares `TAlertType` as exactly `DataTimeout`,
  `OutOfRange_Low`, `OutOfRange_High`, `ChannelDisconnected`, `DataRestored`, and since MBA-1008
  `CorrectionUnavailable` (a sensor's channels held back for lack of a certificate). A new type name is
  parsed, stored and never rendered — so a channel coming back is announced as `DataRestored`, not
  as some more descriptive name.
- **A restore is matched to its disconnect by `deviceId:channel`.** `getChannelDisconnectRanges`
  closes a shaded range only with a `DataRestored` carrying the *same* channel, so a per-channel
  alert must name its channel and its restore must name it again. A restore sent as `ALL` leaves
  that channel shaded for good.

Every field must also be non-empty: `parse-alert-message.ts` returns null on the first blank and
drops the whole alert with nothing logged on either side. That is why device-wide alerts send the
placeholders `Channel:"ALL"` and `Value:"0"` rather than omitting them.

A BL reaches this path through `HardwareDeviceHost.RaiseAlert(type, message, channel)`, which fires
`EventsBus.DeviceAlert` for ServerCore to broadcast. `AlertMessageFormatTests` and
`DeviceRecoveryTests` copy the app's regexes verbatim — update them in the same change as the app.

### Alerts are identified like LoggerData (MBA-967)

Every alert line is built per receiving client by `ServerCore.BuildAlertLine` (via `BuildAlertLineFor`,
from `BroadcastAlertToWebSockets` — the only sender, logged as `[WS TX ALERT]`). Field order and quoting
never change: `CMD, DeviceID, LoggerID, BatchID, Channel, Value, AlertType, Message, Time`. Until
MBA-967 every alert carried the instrument serial, so on the bench (Fluke 2625A as logger 21-337) the
app filed `DeviceID:"FLUKE,2625A"` under a device it did not show and the operator saw nothing.

```
per channel  CMD:"Alert", DeviceID:"31-98", LoggerID:"21-337", BatchID:"31-98", Channel:"14", Value:"0", AlertType:"ChannelDisconnected", Message:"Channel 14 disconnected - no sensor detected", Time:"10/15/2026 09:47:22"
link drop    CMD:"Alert", DeviceID:"21-337", LoggerID:"21-337", BatchID:"21-337", Channel:"ALL", Value:"0", AlertType:"ChannelDisconnected", Message:"Logger 21-337 disconnected - no data received", Time:"10/15/2026 09:51:57"
link back    CMD:"Alert", DeviceID:"21-337", LoggerID:"21-337", BatchID:"21-337", Channel:"ALL", Value:"0", AlertType:"DataRestored", Message:"Logger 21-337 reconnected", Time:"10/15/2026 09:53:53"
legacy       CMD:"Alert", DeviceID:"FLUKE,2625A", LoggerID:"FLUKE,2625A", BatchID:"LIVE", Channel:"ALL", Value:"0", AlertType:"ChannelDisconnected", Message:"Logger FLUKE,2625A disconnected - no data received", Time:"..."
```

- **Per channel** (`Channel:"<n>"`): DeviceID/LoggerID/BatchID are exactly what that client's
  `LoggerData` line for that channel carries — the same `ServerCore.ResolveChannelLabel` (channel
  label, else the last association, else serial/serial/`LIVE`). Two sensors on one logger → each
  channel's alert names its own sensor.
- **A channel's restore carries its disconnect's ids** (review of #30). `BuildAlertLineFor` records,
  per client, the ids each per-channel `ChannelDisconnected` went out under
  (`WebSocketDeviceHost.NoteChannelReportedDown`), and that channel's next `DataRestored` to the client
  reuses them (`TakeChannelReportedDown`). The labels can change in between — a Confirm that drops the
  channel clears its label, and the restore would otherwise go out under the client's last association,
  another sensor, and close nothing. A client that never got the disconnect resolves the restore like
  its LoggerData.
- **Logger-wide** (`Channel:"ALL"`: link drop, link back, `DataTimeout`, the watchdog's `DataRestored`):
  all three ids are the logger's MABA id, as in the app's `LoggerConfiguration`, whose BatchID is the
  logger. The id is the one logger the client has named (`WebSocketDeviceHost.KnownLoggerIds`:
  LoggerConfigurations, channel labels, last association); with several, the one routed to this
  device's family (`ResolveAlertLoggerId`), else none.
- **The device remembers its MABA id** (`HardwareDeviceHost.LastKnownLoggerId`, set by
  `ServerCore.ResolveAndRememberLoggerId` on every LoggerData send and every alert to a client that
  names it). A client that has named **no** logger — a browser that reconnected and has not re-sent its
  setup — gets that id on logger-wide alerts, so a drop announced as 21-337 is not followed by a return
  as FLUKE,2625A, which the app does not pair. A client's own naming always wins, and a client naming
  several it cannot tell apart still gets the serial (the remembered id came from another connection).
  The host outlives its links (reused per serial), so the id survives a USB replug too.
- **It is also learnt before the first scan is journaled (MBA-1107)**, by `ServerCore.LearnLoggerIdFromClients`:
  when a logger is identified (after its BL claims it) and when a browser sends LoggerConfiguration or
  SensorsAssociation. The id is journaled as `LoggerBound`, so this path is stricter than the alerts'
  rule: only an id routed to the device's own family counts (`ResolveLoggerIdForFamily`, even when the
  client names one), and only when every connected client that names one agrees. Otherwise it learns
  nothing, and the broadcast path above decides, as before. Learnt only at broadcast, the first scan
  after Start was journaled before its binding and copied as `FLUKE,2625A@...` without units.
- **No MABA id** (no client ever named the logger, or several loggers that cannot be told apart):
  the pre-MBA-967 line — serial, serial, the client's batch or `LIVE`.
- `{logger}` (`DeviceAlertEventArgs.LoggerNameToken`) in a message becomes the MABA id, or the serial.
- **Link back:** `HardwareDeviceHost.OnConnection` sends `DataRestored` on `ALL` ("Logger 21-337
  reconnected") when the device is identified again **after a drop alert** (`DisconnectAlerted`) — not
  on the first identification and not on a re-init (`ReinitializeBL` does not pass there). It pairs with
  the drop's `ChannelDisconnected` on `deviceId:ALL`, as the watchdog's `DataRestored` pairs with
  `DataTimeout`. Before, the logger came back and polled again with the app still showing it dropped.
- **Channels reported down survive a re-init** (Confirm, USB replug, power-cycle recovery) — the
  Hydra2 BL keeps them; see "The three ways a logger disconnects" in `Systems/Hydra-Group/CLAUDE.md`.
  What a tester sees, sensor on 14 pulled:

  ```
  Confirm, sensor back    Channel 14 disconnected ... → (Confirm) → Channel 14 reconnected - readings resumed   (once, first good scan)
  Confirm, sensor out     Channel 14 disconnected ... → (Confirm) → nothing more until it reads again
  Confirm removes 14      Channel 14 disconnected ... → (Confirm) → DataRestored "Channel 14 removed from the scan - no longer monitored"
  USB replug, sensor out  Channel 14 disconnected ... → Logger 21-337 disconnected → Logger 21-337 reconnected → nothing more about 14
  ```
- Same limit as LoggerData: labels are per socket and per channel number, so two loggers on one socket
  with overlapping channel numbers would share a label - except a unit bound to its logger by serial,
  which is labelled from its own logger's labels (MBA-1129, below).

## Several sensors on one logger: channels add up, readings carry their own sensor (MBA-967)

On Confirm the app sends one `LoggerConfiguration` (every channel of the logger), then one
`SensorsAssociation` **per sensor** (only that sensor's `BatchChannels`), then `Status:"Start"`. Two
rules follow, both fixed after the bench showed sensor A on 1-3 and B on 4-6 leaving only 4-6 scanned
and every reading labelled as B's:

- **`LoggerConfiguration` sets the channel list; a `SensorsAssociation` only adds to it**
  (`HardwareBL_Settings.AddWebSocketSensorChannels` — a union, live and in the held pre-identification
  config). Channels already present change nothing, return null, and so trigger no re-init.
  **Only once that connection has sent a `LoggerConfiguration` for the logger**
  (`WebSocketDeviceHost.HasConfiguredLogger`). Until then a `SensorsAssociation` *replaces* the list and
  that logger's labels, as before: the graph's fallback (dialog never confirmed) and the
  `/websocket-test` page send associations alone, and with add-only they could never narrow the default
  1-20 or stop scanning a device no longer calibrated (review of #21). Per connection, so a reconnect
  must send the full list again - the app's calibration graph does.
- **Labels are per channel.** `WebSocketDeviceHost.ChannelLabels` maps channel → the association that
  named it; a `LoggerConfiguration` for logger L clears L's labels (a new Confirm starts fresh).
  `ServerCore.BuildLoggerDataLines` sends **one `LoggerData` line per distinct label**, same `Time`, in
  the unchanged line format; unlabelled channels go under `Associated*` (the last association) as
  before. With no labels the output is byte-identical to the old single line. Labels are keyed by
  channel number, per socket — with two loggers on one socket using the same channel numbers they
  would collide (as the single association always did). The host also keeps them per logger
  (`ChannelLabelsFor` / `FallbackFor`); a unit bound by serial uses those (MBA-1129).

## Two units of one model on one station (MBA-1129)

Example: 21-337 and 21-357, both Hydra 2625A, on one PC. Design: Jira MBA-1129 comment 39457.

- **Identity.** A unit that reports a serial in `*IDN?` gets its own SN: `FLUKE,2625A_0021337`,
  `DAQ-9600_GEY150853` (`DeviceUnitSn`). A 2625A reports serial 0 until `SERIAL` is written once on the
  bench (write-once EEPROM); then it is model-only (`FLUKE,2625A`), as before. Family matching looks at the
  model part only (`DeviceUnitSn.ModelOf`). Two units with no serial share one SN and cannot share a
  station: the second link takes the host over and `GetDevices` reports `conflictLink`.
- **34401A (MBA-1149).** Its `*IDN?` always says serial 0; MABA writes the manufacturer serial into `CAL:STR`
  once (`docs/devices/temperature/Agilent-34401A/Write-UnitSerial.ps1`). The host asks `CAL:STR?` after the first
  `*IDN?` reply and the SN waits for the answer: `34401A_MY41052233`, else `34401A`. Port discovery asks it too
  (`TransportDiscovery.UnitQueryFor`), for `GetDevices` before identification. **While the answer is awaited the
  tick sends no `*IDN?`** (`HoldIdentificationQuery`; asked up to twice, 3 s each, then model-only): the meter answers ~0.5 s late and a new
  command cancels the answer. The tick sends `*CLS` + `CAL:STR?` in place of its next `*IDN?`: after an interrupted
  `*IDN?` the meter drops the next command (-101 "Invalid character"), and `*CLS` takes that hit. The Agilent family is not in `UnitFamilies` - one settings block (MBA-1152).
- **Which logger is which unit.** The app sends `LoggerSerial` (the logger's
  `MeasurementDevices.SerialNumber`) in LoggerConfiguration - after `LoggerID`, **before `BatchChannels`**,
  which closes the entry - and in SensorsAssociation and Status, never last. `LoggerUnitBindings` keeps
  MABA id ↔ serial, one to one, compared without spaces, case or leading zeros.
- **Setup per unit, only when needed.** `HardwareBL_Settings.ConfigFor(family, sn)` is the family block
  until a message for one unit arrives while another unit of the family is live (`RegisterActiveUnit`).
  Then every live unit of the family gets its own copy (`EnsureUnitConfig`, frozen at what it runs) and the
  message changes only its unit. A lone unit, a model-only SN and a message without a serial keep the
  family block - byte-for-byte the old behaviour. Hydra2 and DAQ-9600 read `ConfigFor`; Hydra3 and the
  rest still read their family block.
- **Routing** (`TryRoute`), for a message with a serial (from `LoggerSerial`, else the logger's binding):
  - the live unit with that serial;
  - else a known unit whose link dropped (`TryFindKnownUnitBySerial`): its own copy takes the setup, or
    the setup waits for it - never another unit;
  - else a unit port discovery heard but that is not identified yet (`NoteUnitSeenBeforeIdentification`):
    the setup waits for it;
  - else the family as before (Masters, else the one live family). One unit of it that reports a
    different serial is another device: the setup waits and the dialog blocks Confirm (decision
    2026-12-30). One unit with no serial cannot be told apart and takes it (the app warns). Several:
    only a unit without a serial can be the logger's, else the setup waits. None: the setup waits - for
    `UnitFamilies` (Hydra2, Daq9600) only; the other families never register a unit and are routed as before.
- **Which logger a device can be** (`ServerCore.CouldBeLoggerOf`, for names, labels and Status): a logger
  bound to a serial is not a device that reports a different serial, nor another known unit. A device
  that reports no serial stays a candidate.
- **A message with no serial** (an older app) writes the family block while no unit of the family has a
  copy, as before. After a split it goes to the one unit not bound to another logger; with none or
  several it is neither applied nor held.
- **Held setups.** `ApplyPendingWebSocketConfig(family, sn, …)` applies a setup held for that unit's serial
  first. With another unit of the family live, a held setup is written to the unit's own copy. When the
  pick is ambiguous only the setups that name no serial are dropped; one held for a serial waits.
- **Unplugged units** stop being live (`UnregisterActiveUnit`, from ServerCore's connection event; the copy
  is kept) and are live again when their link is back (`ReactivateUnit`). A discovered port that stops
  answering, or whose link closes, drops out of `GetDevices`.
- **Re-init, Stop/Start.** `LiveHardwareReconfiguredEventArgs.UnitSn` marks only that unit; a family-block
  change marks the units without a copy. Status reaches the logger's unit by serial or binding (an
  unplugged one included); without one, the family less any unit bound to another logger. A logger's id
  is never given to another unit while its serial is a known unit's, live or unplugged.
- **Names and labels.** A bound unit is named by its own logger (`ResolveAndRememberLoggerId`,
  `LearnLoggerIdFromClients`), never by a tab that configured another logger, and is labelled from
  that logger's labels (`ServerCore.SelectLabels`) in LoggerData, alerts and the journal feed.
- **Journal.** `LoggerBound` carries `"by":"serial"` for a binding made by serial. After a restart that
  binding holds again, and a session that bound two or more units of a family restores each into its own
  copy (`RestoreUnitConfig`); a one-unit session restores into the family block. A session written before
  MBA-1129 named a Fluke unit by its model only: the journal takes that one logger for the unit's full SN
  and renames it (`FindLoggerLocked`, only for a `legacySn` logger - new sessions say `"unitSn":true`).
- **Sign-in DB reload** (`CalibratorDeviceConfigFromDb`) still writes the family block only. A unit with its
  own copy keeps the page's last Confirm.
- **`{"op":"GetDevices"}`** lists each identified unit (`sn, model, serial, family, link, tunnel,
  connected, loggerId, identified:true, boundLoggerId, config: unit|family, conflictLink`), plus links
  that are up but not identified yet (`identified:false`): serial ports whose `*IDN?` reply port
  discovery read (model and serial from that reply, `idn`), and network loggers dialled from the database
  (`loggerId` = the MABA id of their `DB 31-83` tunnel). On a station with configured tunnels
  identification waits for the first Start, and the dialog must still see the unit at the first Confirm.
- **A Start before identification** (bench, 2026-12-30). That first Confirm's Start reaches no device, so it
  resumed nothing, and the unit's first init then kept it stopped when the open session ended with it stopped
  (`ResumeJournaledStop`) - until a second Confirm. A Start that reaches no device certainly the logger's (by
  serial or binding) is now noted (`StartsBeforeIdentification`, with the logger's serial and family); a unit's
  first init takes the note that matches it - by serial, by the MABA id the session has for it, or, for a unit
  with no serial, the only note of its family (or of no known family, as after a restart) that could be its
  logger - whatever the session says, and when
  the session says stopped it scans and journals `ScanStarted`. A Start that reaches a host before its first
  init decided is kept on that host (`NoteStartBeforeJournalCheck`; the hold-stopped decision is taken under
  the same lock). A later Stop for the logger cancels the note, a Stop with no logger id cancels them all, and
  `ServerCore.Stop` clears them (review of #184). A network logger's Start (database list), and any Start that
  carries a serial (decision 2026-12-31), is never taken by a unit without a serial, and a Stop that lands while the check decides wins: both go through the same lock.

## VCT runtime: discovery, the device tick, and identification

These four are the difference between "the instrument answers `*IDN?` but never appears" being a
five-minute question and a five-hour one. All were found against hardware.

**Transports are discovered, not configured.** `Settings/VCT.json` holds **one** tunnel — the TCP
listener, which has nothing to discover because it waits for a device to dial in. A network
instrument cannot be discovered either; its address comes from the database (see "Network loggers"
below), or from a hand-written tunnel in `VCT.json`. Everything else is
found at startup by `ComLayer.TransportDiscovery` and turned into a tunnel by
`ServerCore.DiscoverTransportTunnels`. USB and GPIB are enumerated through VISA (`viFindRsrc`), so a
handle is only ever opened where something answers; serial baud cannot be enumerated, so each
candidate port is probed with `*IDN?` across `SerialBaudCandidates` and the first speed that answers
wins. That last part is what removed the final per-device setting — the PRODIGIT wants 115200 and
the Fluke 9600 on the same adapter.

- **A configured tunnel is left alone** and its port is never probed, so an instrument that does not
  answer `*IDN?` can still be pinned by hand. `AutoDiscoverTransports` (default true) disables the
  whole mechanism.
- **Never probe a Bluetooth COM port.** Opening one can block for many seconds; two on the bench
  stretched startup from ~1.6s to **46s**. `ServerCore.ListProbeableSerialPorts` asks WMI which
  ports are Bluetooth and excludes them — which is why the OS query lives in `ServerCore` and
  `DiscoverSerial` takes the candidate list as a parameter rather than building it.
- **A wrong baud rate still returns bytes**, just meaningless ones. `LooksLikeIdentification`
  therefore requires mostly-printable ASCII with at least one letter; accepting noise would pin an
  instrument to the wrong speed permanently.

**The device tick is re-entrancy-guarded, and it has to be.** `System.Timers.Timer` fires every 2s
whether or not the previous callback finished, and `_TempDeviceHost` is a *shared field* that each
tick clears at the start and reads at the end. Overlapping ticks meant one tick queued a device for
promotion while another cleared the list before it got there — the device was re-queued forever and
never promoted, with no exception and no log. Guarded with `Interlocked` (`_deviceTickRunning`);
the body lives in `DeviceTick()`. Three failure paths that used to be silent now log, including
**an identified device that no BL core claimed** — which is what you see when a `DeviceIdToken` does
not match the SN, or the module is missing from `Settings/ComServerSettings.json`.

**Identification matches the model before the manufacturer.** The HP 53181A and the Agilent 34401A
both answer `HEWLETT-PACKARD`, and the old code compared `Substring(0, 15)` — identical for both, so
the 34401A's `"HEWLETT"` token would claim the counter and drive it with `CONF:VOLT:DC`. Match the
model (`53181A`) first. Any new instrument from a manufacturer already present needs the same
treatment.

**`WebSocketProtocolParaser` does not strip the closing brace.** It splits JSON by hand, so the
**last** field of a message parses with a trailing `}` — `{"CMD":"Status","Value":"Start"}` yields
`Value = "Start}"` and the server ignores it. When sending WS commands by hand, put a throwaway
field last (`,"DeviceID":"0"`). Note the misspelled class name; it is spelled that way in the code.

**`Status:"Stop"` is the logger window's "stop scan" (MBA-967).** The app sends
`CMD:"Status", Value:Stop, DeviceID:"<logger MABA id>"` - `Value` is not the last field, so the
parser quirk above does not bite. It is routed like that logger's `LoggerConfiguration`
(`ResolveLiveFamilyKey`: Masters, else the one live family); with no logger identified it is only
logged and nothing is held. The WS thread only marks the device (`HardwareDeviceHost.RequestStopScanning`);
the next device tick (`CheckDataTimeouts`) carries it out: sessions drained, watchdog put back to idle,
and `Hydra2DeviceBL.StopScanning` parks the state machine, moves `_pollGeneration` on (every polling
loop stops) and sends `SCAN 0` -> `LOG_CLR` -> `*RST`, each after the previous reply. The link stays
open. Until then it **stays stopped**: while `ScanStopped`, the data watchdog and its power-cycle
recovery skip the device, a live reconfiguration (the graph re-sending the saved setup) is dropped, and
a reconnect does not set the BL up - it sends `SCAN 0` -> `LOG_CLR` -> `*RST` again instead, on every
reconnect, because a stop carried out with the link down sends nothing (it logs "Stop recorded ... not
reachable") and the logger goes on scanning into its own memory. "The logger is stopped" is logged only
after the whole sequence was acknowledged over a live link. A BL whose `CanStopScanning` is false is
left exactly as it was (nothing drained, watchdog untouched). **Only the next Confirm restarts it** - its `Status:"Start"` calls
`RequestResumeScanning`, which marks a re-init even when the configuration is unchanged. A Start for a
logger that was not stopped does what it always did. Before MBA-967, Stop closed every hardware link
once; nothing sent it, and rediscovery reopened the ports within 30 s.

## Live reconfiguration (MBA-974) and why `ReinitializeBL` has one safe caller

A `SensorsAssociation`/`LoggerConfiguration` message arriving while a device is already connected
updates `HardwareBL_Settings`'s in-memory `Channels`/`MeasurementRate`/`Interval` — nothing more. The
BL only ever reads that settings object once, during its init state machine (InitSystem → DateSync →
Rate → InitChannels → Logs), which runs to completion once per connect and is never ticked again
(`BaseBLDevice.Step__Start_Work` sends `CurrentStep` to `Close` once all states finish). So a channel
added while connected is silently never scanned until the device happens to reconnect while that
channel count is the current one in memory — which is a race, not a guarantee. Confirmed live against
a real Fluke 2625A: `HardwareBL_Settings.ApplyWebSocketConfig` logged `Applied channels ...
channels=[1,2,3,5,11,15]` while `[HYDRA HandleLogData] Received LogsResponse: Measurements.Count=4,
Configured Channels.Count=6` kept firing on every poll.

The fix is to re-run the BL's init sequence (`HardwareDeviceHost.ReinitializeBL`, the same MBA-962
power-cycle-recovery entry point) whenever a live change lands — but **`ReinitializeBL` has exactly
one safe caller: `ServerCore.CheckDataTimeouts`, on the device tick thread, after `DeviceHost_Slim`'s
read lock is released.** Two reasons, both real and both only show up on real hardware, never in a
test:

- `ReinitializeBL` → `BL.OnConnection(true)` resets `CurrentStep`/`States_CurrentIndex` and every
  state. `BL.OnTimer()` (`Step__Start_Work`) runs on the device tick and can be mid-`DoWork` on that
  same state array at any moment. Calling `ReinitializeBL` from anywhere else races the tick.
- `OnCreateStates()` does a blocking SQL read (`HC.Init(...).GetAwaiter().GetResult()`). Calling
  `ReinitializeBL` while holding `DeviceHost_Slim`'s lock — e.g. inline from a WebSocket message
  handler — blocks that thread for the read's duration and stalls anything waiting on the write lock.

So a live-reconfiguration trigger (`ServerCore.MainEventsBus_LiveHardwareReconfigured`, the WS event
handler) must never call `ReinitializeBL` itself. It marks the device instead
(`HardwareDeviceHost.MarkPendingReconfigure`/`TakePendingReconfigureReason`, `Interlocked` so a mark
from the WS thread and a take from the tick thread never race) and `CheckDataTimeouts` folds marked
devices into the same `toRecover` list it already uses for power-cycle recovery. Two marks before the
next tick coalesce into one re-init rather than the second restarting the first mid-sequence — this
is exactly what happens if a `SensorsAssociation` and a `LoggerConfiguration` for the same change
arrive back to back, which they normally do.


## Network loggers: where they are recorded (MBA-1071)

MABA's master loggers that sit on the office network - GW Instek **DAQ-9600** and Fluke **Hydra III
2638A**, all on `10.3.3.x` - are recorded in `dbo.MeasurementDevices.IP` as `IP:port`. They are listed
on port **3490**: verified on the DAQ-9600, whose factory socket port it is (nothing listens on the
5025 its manual gives); not yet tried on a Hydra III. The owner's master list (`IP:port,MABA` per
line) is kept outside the repo; on 2026-12-03 all 16 listed loggers with a record carried their IP on
STAGE and PROD, filled by `database/data/Set-NetworkLoggerIPs.sql`. The other two on that list, Hydra
III 21-527 and 21-596, are out of use (Nofar, Jira 39310) and have no record; they are off the list.

- **MBA-1071 is the standing ticket for adding an instrument.** Every new device or unit goes through
  it, and stays In Progress. What a new unit needs is step 9 of the `bringing-up-an-instrument` skill;
  a new family is the whole touch-list there, and a network instrument's tunnel is its step 6.
- **A network logger's `Connection` must be `IP`.** The app's logger setup only knows `COM` and `IP`
  and opens anything else as COM. All 16
  were set to `IP` on 2026-12-14, on STAGE and PROD, by `database/data/Set-NetworkLoggerConnection.sql`
  (PR #128). Until MBA-1126 a COM save with no station name wrote its port over the address, and only
  re-running `Set-NetworkLoggerIPs.sql` brought it back; since MBA-1126 **no COM save writes `IP`**.
- **No COM port is kept anywhere (MBA-1129).** MBA-1122 saved one per station PC
  (`dbo.LoggerStationComPort`) and ComServer wrote it into the serial tunnel. No station ever used it (Jira
  39336): it was read only with a calibrator e-mail, which a station lacks at startup, and a sign-in
  applied it after the serial ports were open, so it only claimed the port and rediscovery skipped it.
  The table and `GetLoggerStationComPorts` are dropped, the app's dialog has no port, and
  `CalibratorLoggerSettingsFromDb` loads only network loggers. Serial loggers are found by discovery; one
  that does not answer `*IDN?` is pinned by hand in the station's `VCT.json`.
  `database/data/Clean-LoggerConnectionData.sql` cleared the legacy COM ports from `IP` (written before
  MBA-1126), so **`IP` holds only network addresses**, and turned the imported `Connection` text
  (`RS-232`, `USB`, `… + LAN`) into `COM` / `IP`.
- **The station name.** The browser asks VCT `{"op":"GetStation"}` and gets
  `{"op":"Station","name":<Environment.MachineName>}` (MBA-1122); saves send it as `@WorkstationName`,
  for the per-station connection below.
- **USB or network is chosen per station PC (MBA-1126)** for a logger that has both (Nofar, Jira 39310
  point 2): `dbo.LoggerLastStation.Connection`, written by every COM or IP save made on a station. A
  station save no longer writes a `COM` or `IP` `MeasurementDevices.Connection`; it is the default for every
  other station and for a page off the station. Any other value there (NULL, or imported text the
  MBA-1129 clean-up missed) is replaced by the station's choice. `IP` keeps the logger's network address:
  only an IP save writes it; no COM save does, on a station or off it. `GetLogersConfiguredByCalibrator
  @WorkstationName` and `GetLoggerStationConnections` report the station's connection when the logger was
  last set up there, else the logger row's (MBA-1129 removed the two review-of-#168 exceptions with the
  saved port). The app's logger setup offers LAN only for a logger with an address and pre-selects this
  station's choice (`dbo.GetLoggerStationConnections`).
- **The station dials the network loggers that were set up on it, from `MeasurementDevices.IP`**
  (MBA-1071). A logger belongs to the computer it was last set up on, not to the signed-in calibrator:
  one calibrator account is often on several stations at once - several computers taken out to a site,
  and shared in-house computers signed in under a general account like "Temp computer 1" (Nofar, Jira
  39310; the first version assumed one calibrator per station and never shipped). A COM or IP save made on
  a station records the station and its choice in `dbo.LoggerLastStation` (one row per logger, `Connection`
  `COM` or `IP`; written by `AssignMeasurmentDevicesToCalibrator` from `@WorkstationName`, the machine name
  MBA-1122 already sends). A station save with any other protocol clears the row, and a save with no
  station name leaves it. The table starts empty: each network logger has to be saved once on its
  station. `CalibratorLoggerSettingsFromDb.LoadNetworkLoggers` calls
  `dbo.GetStationNetworkLoggers @WorkstationName = Environment.MachineName`: loggers whose row says this
  station and `IP`, with an address in `MeasurementDevices.IP`, and a live sensor
  relation. It adds one in-memory
  tunnel per address, named `DB <MABA no.>` (`Settings/DatabaseTunnels.cs`; recognised by the object, not
  the name). It runs at startup (`LoadNetworkLoggersAtStartup`, no sign-in needed) and every
  `RediscoverIntervalSeconds` (`RefreshNetworkLoggers`, quiet unless the list changes; the timer starts after
  the startup load and never overlaps itself), because a save in the app sends the station nothing. A
  sign-in does not reload it. To move a logger, open its setup on the other computer and save: within one
  refresh the old station drops it from its list, its next rediscovery pass closes the open link
  (`ServerCore.CloseUnlistedNetworkLinks`, journaled as `no longer set up on this station`; a DAQ-9600 takes
  one client), and the new station dials it on a pass after that. The rediscovery pass dials them, so that
  timer now always runs; with `RediscoverIntervalSeconds` 0 the list is read only at startup and nothing is
  closed. A failed read keeps the list already dialled and is logged once.
  `SkipCalibratorLoggerFromDatabase` turns this off. They are never
  written to `VCT.json`. A logger is dialled only after someone saves its setup in the app on a station
  (then within one refresh interval, about 30 s, plus one rediscovery pass). Moving a logger in the middle of a
  calibration ends that station's scan of it. A hand-written
  `TcpClientAddress` tunnel in `VCT.json` still works, and an address it already dials is not added
  twice. The connection itself (`TcpInstrumentCom`, MBA-1058, #87) was verified against DAQ-9600 31-83
  on 2026-11-26.
- **The station journal records them (MBA-1096, Jira 39136).** `NetworkLoggerLoads.Changed` (raised after its
  lock is left, so it can arrive out of order: receivers keep the highest `Version`) hands to
  `ServerCore.NetworkLoggersChanged`, which keeps the newest and gives it to the journal: each changed list; a load
  that failed (once); and an unchanged list read again after a failed load (raised as `station`, tunnels and links
  kept). The event names the station (`station`, its computer name; MBA-1071 2026-12-24, it was `calibrator`). A failed dial of a DB logger that left the list meanwhile is neither counted nor
  journaled (`ServerCore.NetworkTunnelStillListed`, and the journal's record ignores it too). The journal keeps the list and the open links per run
  (`Journal/NetworkLoggerRecord.cs`, under its lock) because the list loads before any session is open: each
  session starts with a `NetworkLoggers` event (`why` `sessionStart` / `resumed`), and a change while one is open
  is written at once (`station` / `list` / `loadFailed`, with `leftList` and `skipped`). Links:
  `NetworkLoggerConnected` (`afterFailures`), `NetworkLoggerDropped` (`upSeconds`, from `LayerClosed`; `reason` is
  `server stopping`, else `TcpInstrumentCom.CloseReason` - the instrument closed it, read / send failed, could not be
  added - else `closed by VCT`) and `NetworkLoggerUnreachable` (first failure of a run only; kept until the link opens
  and listed at a session start as `unreachable` / `unreachableLinks`), each with `source` `db` (MABA no.) or `config`
  (a `VCT.json` tunnel name). Never sent to browsers: the feed forwards browser events only.
- **The Hydra III has never run over the network.** `Hydra3BLCore` has only been used on a local
  connection; its first network run is still to be captured into its `protocol.md`.
- **A direct cable (no office network) needs nothing.** Every calibration station has a fixed address
  on its Ethernet card, `10.3.4.x` / `255.255.0.0` (x = the laptop's number), in the same `10.3.0.0/16`
  as the loggers' `10.3.3.x`, so a logger plugged straight into a station connects, and its address is
  the same in the office and on the cable. Keep `10.3.4.x` for stations only. A PC
  that is not a station (DHCP) gets `169.254.x.x` on a cable and needs a temporary free `10.3.x.x/16`.
  Details: the DAQ-9600 `protocol.md`, "כבל ישיר למחשב".
- **Never touch an instrument's Telnet port.** It locks after three wrong passwords. Check an
  instrument with `*IDN?` on 3490 (reply ends in `\n` only on the DAQ-9600).
