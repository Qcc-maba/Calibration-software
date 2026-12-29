# database — SQL Server objects

Claude Code loads this file when working under `database/`. Where each kind of file goes, the
`@Apply BIT = 0` dry-run house style, idempotency, the `stg` schema trap, the two "inactive" flags,
measuring a shared function's blast radius, and the order of work across STAGE and PROD are the
**`changing-a-database`** skill — read it before writing anything that changes a server.
`database/Compare-Schema.ps1` diffs the STAGE and PROD schemas.

Besides the folders in that skill's table (`procedures/`, `schema/`, `constraints/`, `data/`,
`diagnostics/`), this directory also holds `jobs/`, `sync/`, `tests/`, `deploy-prod/` and
`_rollback/`.

Rules that cross areas — addressing rows by their Priority key, how STAGE and PROD differ, the two SQL
Servers, and Priority's data traps — are in the root `CLAUDE.md`.

## Moments are UTC, days are DATE (MBA-1020)

The server runs in Jerusalem time, but nothing may depend on that. `database/Check-TimeZoneUsage.ps1`
fails on any module, default or job that breaks these rules; run it with Compare-Schema before a PROD
deploy, and list a justified exception in `TimeZone-Check.allowed.txt`.

- **A moment** (created, updated, sent, recorded, a cycle start, a marker) is `DATETIME2` in UTC:
  write `SYSUTCDATETIME()`, never `GETDATE()`, `SYSDATETIME()` or `CURRENT_TIMESTAMP`.
- **A calendar day** (due date, next calibration, work-plan or assignment day, receiving and return
  dates) is `DATE` and is never converted.
- **"Today"** is `dbo.fnIsraelToday()`, "now in Israel" `dbo.fnIsraelNow()`; read either into a
  variable once (a clock-reading function is not inlined and would run per row). To filter a UTC
  column by Israel days, take the bounds from `dbo.fnIsraelDayUtc`. A moment shown as text inside SQL
  goes through `dbo.fnUtcToIsrael`; otherwise procedures return UTC and the app converts.
- **Priority** stays local (minutes since 1988): in through `dbo.fnPriorityMinutesToUtc` (moments) or
  `dbo.fnPriorityMinutesToDate` (days), out through `dbo.fnUtcToPriorityMinutes` or
  `dbo.fnDateToPriorityMinutes`. No `@Epoch` copies.
- **Kept local on purpose:** `CalibrationSamples.ScanTimeLocal` and `CalibrationManualReadings.ReadingTimeLocal`
  (station wall clock, next to their UTC twins), and `MeasurementDevicesCorrections.CreatedDate`
  (kyulan's `DateAdded`, the SSIS package's watermark).
- Existing rows were converted once by `database/data/Convert-LocalTimesToUtc.sql`; a new date/time
  column must be added to its `@Convert` or `@Keep` list, or the script refuses to run again.

## Never name the Priority server in a module (MBA-1028)

STAGE and PROD share one AWS instance and one set of procedure files, so a server name in a file
is the same server on both. STAGE reads `priority-test` through `[PRIORITY_TEST]`; PROD reads live
Priority through `[31.168.173.93]`. Which one a database uses is the row in
`dbo.PriorityLinkedServer`, changed only by `dbo.SetPriorityLinkedServer` (dry run by default).

- **OPENQUERY:** build the SQL dynamically. A static `OPENQUERY(...)` moves unchanged into
  `EXEC dbo.BuildPriorityOpenQuery @RemoteQuery = N'...', @OpenQuery = @Oq OUTPUT`; then
  `INSERT INTO #T (...) EXEC sys.sp_executesql @Sql`. Where the SQL is already dynamic, splice the
  name from `EXEC dbo.GetPriorityLinkedServer @QuotedName = @PriorityLink OUTPUT`.
- **Four-part names:** use the synonyms `prio.<TABLE>`. A new remote table goes into the list in
  `dbo.SetPriorityLinkedServer` first, and that procedure is re-run on both databases.
- `SELECT * INTO #T FROM OPENQUERY(...)` cannot become dynamic (the temp table would die with the
  `sp_executesql` scope): declare `#T`, with Priority's `varchar` as **`NVARCHAR`**. A `varchar`
  column in this database's Latin collation turns Hebrew into `?`.
- `database/tests/Test-PriorityLinkedServer.sql` fails on any module that names a server, and checks
  that the link reaches the right machine. Run it after every deploy, on both databases.
- **Deploy order on a database that does not have the setting yet** (PROD, a fresh copy): the
  table `dbo.PriorityLinkedServer`, then `dbo.fnPriorityLinkRefusal`, `dbo.GetPriorityLinkedServer`,
  `dbo.BuildPriorityOpenQuery`, `dbo.SetPriorityLinkedServer`, then `SetPriorityLinkedServer` with
  `@Apply = 1` (it creates the row and the `prio` synonyms), and only then the readers. A reader
  deployed earlier fails on every call (208 or 51020), the order screen included. Then the test.
- One-off scripts that read Priority refuse to run outside `CalibratorProd` unless rewritten with
  `dbo.BuildPriorityOpenQuery`; they are not modules, so the test cannot see them.

The resolver refuses rather than guessing: no row (51020), or a server wrong for the database
(51021, `dbo.fnPriorityLinkRefusal`, the only module that may contain the production address).

## Cancelled Priority service calls (MBA-1073)

- When Priority cancels a service call it opens a replacement and moves the MABA number to it; the
  cancelled call keeps **no** `MBANUM`. Find a row's replacement by our own `MbaReportNumber`, else
  by the same `SERN` + `DOC_N`. Never by the cancelled DOC.
- `dbo.ReconcileCancelledServiceCalls` (hourly, from `stg.MergeOrdersData`) repoints a device row to
  its replacement or retires it. **`IsCancelled = 1` on `OrderDetailsItems` means "retired because
  Priority cancelled the call"** and always comes with `IsDeleted = 1`, so a user's delete
  (`IsCancelled = 0`) stays distinguishable. A row someone worked on is never retired, only reported.
- **A replacement is often NOT the same device on the same order line** (PROD 2026-12-06: of 24,
  7 were; 8 had no line, 6 sat on another order, 3 were another device with the same MABA number).
  A row is repointed only to the same `SERN` on its own line or on none; everything else is a
  `Review-*` row, listed per applied run in `dbo.ReconcileCancelledServiceCallsLog`.
- **The hourly items MERGE must not write columns the app or another job owns.** Until 2026-12-06
  its change test was always true (it compared `UpdatedDate` with `GETDATE()`), so it rewrote every
  in-window row hourly and fed NULL into `ActualCalibrationDate` (saved by the wizard) and
  `CustomerReceivingDate` (filled by the 02:00 `RefreshPackingDataFromPriority`), and it reset
  `UpdateUserID` to 0 on every real change. All three are now insert-only there; `UpdatedDate` is
  still set on a real change. Rows older than that fix may have lost those values.
- `stg.MergeOrdersData` skips DOCs listed in `dbo.PriorityCancelledServiceCalls`; deploy the table
  before the procedure, or every sync fails.
- **`OrderDetailsItemId` alone is not unique** (an identity, but STAGE has one id on two rows). Key
  writes on `(OrderDetailId, OrderDetailsItemId)`, the table's primary key.

## The wizard's "already assigned" error is a business rule

`dbo.AssignMeasurmentDeviceToOrderDetailsItems` throws `51000, 'Sensor with specified channel(s)
already assigned to other device.'` when the same logger + sensor pair is used on two devices of one
order line. Despite the message the guard **ignores channels**, so a 5-channel sensor cannot serve
two devices on one line even on different channels. The router maps it to a tRPC `CONFLICT` and the
screen shows a Hebrew message; before that it surfaced as a bare 500. Changing the rule is the
procedure owner's call, not a bug to fix in passing.

**Reproduce a write-path error without writing:** pyodbc with `autocommit=False`, execute the
procedure, read the exception, `rollback()`. Only a faithful payload reproduces — a guessed one
"succeeds" and proves nothing. This is what produced the real text behind two "Internal server
error"s in one afternoon.

## Master compensation: one set of tables for every certificate (MBA-950)

- Every certificate is a row in `dbo.DeviceCorrectionSets` (device, quantity, `CorVersion`,
  `CorrectionMethodId`) with its POINTS in `dbo.DeviceCorrectionPoints` (`Reference`, `Reading`;
  `Deviation` is computed). `dbo.CorrectionMethods`: 1 = one-axis interpolation, 2 = two-axis
  (`ConditionMeasurementId` / `ConditionValue`, e.g. humidity over temperature).
- `dbo.fnDeviceCorrection` is the only place compensation is computed;
  `dbo.fnCurrentDeviceCorrectionSet` is the only definition of "current" (highest live `CorVersion`
  of that quantity). `fnMasterValueAfterCorrection` and `fnHumidityAfterCorrection` are wrappers kept
  for their callers.
- `CorVersion` is numbered across the device (MABA 2000 does the same), but each quantity has its own
  current certificate: saving one quantity never hides another. No carry-forward copies.
- Humidity: triangle interpolation at the master's *compensated* temperature (Nofar, 38472). An RH
  row's temperature input is the other row of its `PairId`, compensated against that row's own master.
- MABA 2000 certificates arrive hourly through `stg.MergeMeasurementDevicesCorrection`, which writes
  the new tables and still archives into the old `dbo.MeasurementDevicesCorrections`: the SSIS
  package reads `MAX(CreatedDate)` from that table as its hourly watermark, so it must keep
  receiving rows (or be replaced by a same-name view). `dbo.GetMeasurementDevicesCorrections` (the station) returns the current
  one-axis certificate as range rows, the same shape as before.
- The old tables `dbo.MeasurementDevicesCorrections` and `dbo.MeasurementDevicesHumidityCorrections`
  are no longer read. Migration: `database/data/Migrate-DeviceCorrections.sql`; proof:
  `database/diagnostics/Compare-DeviceCorrection-Legacy.sql`.
- `THROW` returns an **empty message** when its text contains `%`. Write "percent RH".
- `dbo.GetMasterValuesAfterCorrection` gives the sensors table the same numbers before a save.
  The browser must not compute compensation itself.
- A **Simulation** line's master is not corrected (MBA-819, Nofar 39292): the read procedures
  (`GetCalibrationValuesFor(Many)OrderDetailItem(s)`) use the reading as typed when the line's
  `SecondaryCategoryId` is 7, decided on every read and never stored. The live procedure does not
  know the category, so its caller must send `IsCompensated` for those rows. The app's sensors table
  does (`withSimulationMasterAsIs`).

## One record per temperature/humidity device (MBA-1019)

- A device that measures several quantities is ONE record with one row per range in
  `dbo.MeasurementDeviceRanges` (quantity, limits, unit, resolution, dates; no calibration date =
  "Not calibrated"). 30-1000-1 / 30-1000-2 became 30-1000. A device with no range rows keeps its
  single range on `dbo.MeasurementDevices`; `dbo.fnMeasurementDeviceRanges` reads both shapes.
- The device record is derived from its ranges: CalibrationDate = latest, NextCalibration =
  furthest (Nofar, 38566); slot 1 = Temperature, slot 2 = Humidity (MBA-902's WorkRange*2);
  MeasurementId = °C, so the station, which asks for certificates by number only, keeps getting the
  temperature curve. Whoever writes a range writes these in the same transaction.
- **Turn a MABA number into a device only through `dbo.fnDeviceForMabaId`.** MABA 2000 (kyulan)
  and station settings still use the old numbers. It answers the merged device whose range came
  from that number (`LegacyMabaID`) with that range's quantity, else the active device with exactly
  that number. The old number wins: it is retired, so a record created with it anyway must not
  capture certificates. No suffix is parsed: 30-700-2 was °C.
  Users: the hourly sync, the station's certificate read (`GetMeasurementDevicesCorrections`),
  `ImportMissingDevicesFromKyulan` and create/edit device (51071 for an old number). The one-off
  kyulan imports `ImportInstrumentWorkRangeFromKyulan`, `ImportMeasurementDeviceClassFromKyulan`
  and `BackfillSensorWorkRangeFromText` still match `MabaID` directly, so they skip merged devices
  (and count them as unknown). Before running one again, route it through the function and have
  it write the device's ranges, not only its columns.
- Merge script: `database/data/Merge-SuffixedMeasurementDevices.sql`. 30- by pattern; 21- / 31-
  only by the explicit list Nofar reviewed (some are separate probes: 21-712). Her answer (Jira
  39290) is in `@Bases`; a meter with two probes is `@Pairs` (each probe keeps its first record's
  number, so its range has no `LegacyMabaID`); corrected serials are `@Serials`. Listed records
  with no quantity and no certificate take their suffix's (-1/-3 °C, -2/-4 %RH); `@RetireCerts`
  sets a record's certificates aside first (21-403-2). A listed probe's 0 to 1 is its analog range
  in volts: the range takes its digital 0-100 (Jira 39311; alerts by reading path = MBA-801).
  21-711 (dew point) is pending. Deleted link rows that would collide on a key stay on the retired
  record. Tests:
  `database/tests/Test-MergedDeviceOldNumbers.sql`.

