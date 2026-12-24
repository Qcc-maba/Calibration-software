/*
    Merge-SuffixedMeasurementDevices                                                    MBA-1019
    ---------------------------------------------------------------------------------------------
    Makes each temperature/humidity device ONE record with named ranges: 30-1000-1 (°C) and
    30-1000-2 (%RH) become 30-1000 with a Temperature and a Humidity range
    (dbo.MeasurementDeviceRanges). The certificates and history of both records move to it.

    WHY (measured read-only 2026-12-02, PROD; STAGE within 1):
      976 active records match 30-<n>-1 / 30-<n>-2: 570 base numbers, 406 with both, 160 with -1
      only (temperature-only loggers, all out of use - Nofar 38568), 4 with -2 only (30-121, 30-125,
      30-126, 30-700; inactive - 38566). 300 base numbers already exist as their own record
      (297 'Data logger' + 3 unclassed, no quantity, no certificate); STAGE's calibrations already
      use those (1,235 points on 35 of them). On PROD the only rows hanging off the suffixed records
      are certificates (12,228 old-table rows on -1, 2,037 on -2); every history table is near empty.
      21- / 31- devices are listed per base number in @Bases after Nofar's review (38571/38572):
      some of them are separate probes that must stay separate (21-712).

    2026-12-23, Nofar's answer (Jira 39290; one answer for MBA-1019 and MBA-928):
      @Bases   = group A (45 probes, every 31- temperature + humidity probe among them, like the 30-
                 loggers) plus 21-488, 31-68 (both keep the base record's serial), 21-395 (one
                 chamber) and 21-403 (see @RetireCerts). Not listed: groups C and E, 21-401 (do not
                 merge); 21-711 (see "Not yet").
      @Pairs   = group B: one meter with two probes. Each probe becomes its own device under the
                 number of its first record: 21-544-1 takes 21-544-2, 21-544-3 takes 21-544-4; the
                 same for 21-570 and 21-604. The meter's own record (21-544) is left as it is.
      @Serials = serial numbers she named: 21-604-1 is 20611080 (-3 keeps 61875064); 21-488 and
                 31-68 are checked against hers and set only if they differ (leading zeros aside).
      @RetireCerts = records whose certificates are made inactive (IsDeleted = 1, kept) before the
                 merge, so the record takes its suffix's quantity: 21-403-2's only certificate is a
                 2014 TEMPERATURE calibration; it becomes the Humidity range (Nofar, Jira 39311).
                 Those certificates stay on the retired record they were entered on (moved, they
                 would keep their MABA 2000 version, and the hourly sync could append a later
                 certificate of 21-403 with the same version to them - PR #167 review).
      Decimal places (MBA-843): each range takes its record's Default/HighestDecimalPlaces; the
                 survivor takes the Temperature range's default (else its only range's) and the
                 highest of all ranges, as dbo.ImportInstrumentPrecisionFromKyulan derives them.
      0 to 1:    36 of the listed numbers have WorkRangeMin 0 / WorkRangeMax 1 on both records (three
                 more temperature records say -273.15 to 1: 21-403-1, 21-405-1, 21-561-1). That
                 is the probe's ANALOG range in volts (HC / HP probes read through a logger); their
                 digital range is 0-100 (°C, and %RH for humidity). The ranges are created with the
                 digital 0-100 (Nofar, Jira 39311). Alerts by reading path (analog through a logger
                 against 0-1 V, digital against the probe's range) are MBA-801.
      Not yet:   21-711 (temperature + dew point): the dew-point range and its correction are
                 pending (Nofar, Jira 39311).
      Most 21- / 31- records carry no quantity and no certificate (48 of the 50 -2, 20 of the -1 on
      STAGE), unlike the 30- loggers. For the listed records only, such a record's quantity follows
      its suffix: -1 / -3 = °C, -2 / -4 = %RH, as Nofar described these probes.

    THE RULE, per base number (for @Pairs, per probe: the "base number" is the probe's first record):
      quantity of a record = the quantity of its live certificates (dbo.DeviceCorrectionSets); a
                 record with none takes its own MeasurementId. Not the suffix: 30-700-2 is °C.
                 A listed 21- / 31- record with neither takes its suffix's (see above).
      survivor = the active record with the base number when it exists (decided 2026-12-02);
                 otherwise the °C record, else the only one, RENAMED to the base number. A probe of
                 @Pairs keeps its first record, which keeps its number; its range gets no old number
                 (dbo.fnDeviceForMabaId would otherwise call the device's own number retired).
      every other record: its links and certificates move to the survivor (certificates keep
                 LegacyMeasurementDevicesId = the record they were entered on), then it is
                 retired: IsDeleted = 1, RemoveDate = UpdateDate = one shared timestamp.
      ranges   = one dbo.MeasurementDeviceRanges row per record: its WorkRangeMin/Max, its dates,
                 AllowMin/MaxOutOfRange; the UNIT follows the quantity (°C / %RH), because
                 WorkRangeUnitId said °C on 397 of the 410 -2 records. LegacyMabaID = the old
                 number, which dbo.fnDeviceForMabaId resolves for the MABA 2000 sync.
      survivor record, derived from its ranges: MeasurementId = °C when it has a Temperature range
                 (the station asks for certificates by number only and must keep getting the
                 temperature curve; dbo.GetMeasurementDevicesCorrections), else the only
                 quantity; slot 1 = Temperature range, slot 2 = Humidity range (MBA-902);
                 CalibrationDate = latest, NextCalibration = furthest of the ranges (Nofar 38566),
                 kept as they were when no range has a date. 30- survivors are classed 'Data
                 logger'; others keep their class (or take the record's when they have none).
                 A renamed record gets 'MBA-1019: was <old number>' in Note.

    A base number is REFUSED, and nothing of it is written, when:
      - a record has certificates of more than one quantity, or a quantity other than °C / %RH;
      - two records have the same quantity;
      - the existing base record already has a live certificate of a quantity a record brings
        (the versions could collide; someone has to look);
      - a record's work range has its minimum above its maximum;
      - a logger-sensor link joins two records of the device (it would become a self-link);
      - moving its links would make a link row equal to another live one (a logger holding both
        -1 and -2, an order item listing both): which row is right is a decision;
      - moving a LIVE link row would give it the unique key of another row, deleted ones included
        (SensorToLoggerRelation, ChannelsToSensorRelation, CarsToEquipment, LoggerStationComPort,
        LoggerLastStation).
    A DELETED link row whose moved key would equal another row's is not moved: it stays on the
    retired record it was made on (21-540-1 and -2 were both put on logger 21-337 in the same second
    and removed again; moved, the two history rows would be one key). Nothing else is lost.
    The run refuses outright when a foreign key to MeasurementDevices comes from a table this script
    does not know about, since its rows would not be moved.

    Run with @Apply = 0 first. The dry run performs EVERY write inside a transaction and rolls it
    back, so a unique index or check that would fail fails here too. It returns:
      1. the plan, one row per record: KEEP+RENAME / KEEP (a probe of @Pairs) / RETIRE / REFUSED,
         quantity, range, survivor;
      2. every device row the run changes, AS IT IS BEFORE THE RUN (survivors and retired records);
      3. the moved rows per table and column (with their keys);
      4. the totals;
      5. listed numbers with no active record or only one, and @Serials entries not set.
    Idempotent: after an apply, no active record is left to merge and a re-run reports nothing (a
    record that already has ranges - a probe of @Pairs - is never taken again). Re-run it after a
    refused number is sorted out; result 5 then lists the numbers already merged as "no record".

    BEFORE APPLYING, save results 2 and 3 of the apply run itself (the before-values are taken
    before its writes) as database/_rollback/<database>.MeasurementDevices.before-MBA-1019.csv and
    ...moves.before-MBA-1019.csv. They are the only record of what the survivors looked like.

    UNDO (all rows of one run share its RemoveDate, printed as RunStamp):
      DELETE dbo.MeasurementDeviceRanges WHERE CreateDate = '<RunStamp>';
      every row of result 2: put back MabaID, MainClassId, MeasurementId, the six WorkRange
      columns, CalibrationDate, NextCalibration, SerialNumber, DefaultDecimalPlaces,
      HighestDecimalPlaces, UpdateDate and Note, and for RETIRED rows
      IsDeleted = 0, RemoveDate = NULL (match on ID within one database);
      every row of result 3: set its column back to its FromId; for 'IsDeleted (retired)' rows
      set IsDeleted = 0 on those DeviceCorrectionSetIds (their keys). SensorToLoggerRelation,
      ChannelsToSensorRelation and CarsToEquipment have no single key: theirs is logged whole, as
      it is AFTER the move (logger|sensor|CreateDate, sensor|logger|channel, device|car|CreatedDate).
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DROP TABLE IF EXISTS #Rec, #Grp, #Plan, #Map, #Rng, #MoveLog, #K, #Stay;

DECLARE @Apply BIT = 0;

/* 21- / 31- base numbers to merge, filled from Nofar's review of 38572 (her answer: Jira 39290).
   Numbers, so they mean the same device on STAGE and PROD. Every 30-<n>-1 / -2 is merged by pattern. */
DECLARE @Bases TABLE (Base NVARCHAR(50) COLLATE DATABASE_DEFAULT PRIMARY KEY);
INSERT @Bases (Base) VALUES
    /* A: HC2-S / HC2-A probes */
    (N'21-317'), (N'21-325'), (N'21-326'), (N'21-360'), (N'21-371'), (N'21-405'), (N'21-406'), (N'21-420'),
    (N'21-427'), (N'21-428'), (N'21-456'), (N'21-457'), (N'21-476'), (N'21-484'), (N'21-485'), (N'21-486'),
    (N'21-487'), (N'21-538'), (N'21-539'), (N'21-540'), (N'21-561'), (N'21-562'), (N'21-563'), (N'21-564'),
    (N'21-565'), (N'31-3'), (N'31-4'), (N'31-5'), (N'31-6'), (N'31-18'), (N'31-22'), (N'31-23'), (N'31-67'),
    (N'31-69'),
    /* A: HP23-A / HP-32 meters with a probe */
    (N'21-545'), (N'21-581'), (N'21-620'), (N'31-7'), (N'31-8'), (N'31-70'), (N'31-71'), (N'31-84'), (N'31-85'),
    /* A: other */
    (N'21-505'), (N'21-662'),
    /* F: checked by Nofar */
    (N'21-488'), (N'31-68'), (N'21-395'), (N'21-403');

/* records whose certificates become inactive before the merge (kept, IsDeleted = 1) */
DECLARE @RetireCerts TABLE (MabaID NVARCHAR(50) COLLATE DATABASE_DEFAULT PRIMARY KEY);
INSERT @RetireCerts (MabaID) VALUES (N'21-403-2');

/* B: one meter with two probes. Each probe becomes its own device under its first record's number. */
DECLARE @Pairs TABLE (Device NVARCHAR(50) COLLATE DATABASE_DEFAULT NOT NULL,
                      MabaID NVARCHAR(50) COLLATE DATABASE_DEFAULT PRIMARY KEY);
INSERT @Pairs (Device, MabaID) VALUES
    (N'21-544-1', N'21-544-1'), (N'21-544-1', N'21-544-2'), (N'21-544-3', N'21-544-3'), (N'21-544-3', N'21-544-4'),
    (N'21-570-1', N'21-570-1'), (N'21-570-1', N'21-570-2'), (N'21-570-3', N'21-570-3'), (N'21-570-3', N'21-570-4'),
    (N'21-604-1', N'21-604-1'), (N'21-604-1', N'21-604-2'), (N'21-604-3', N'21-604-3'), (N'21-604-3', N'21-604-4');

/* serial numbers Nofar corrected, set on the merged device */
DECLARE @Serials TABLE (MabaID NVARCHAR(50) COLLATE DATABASE_DEFAULT PRIMARY KEY, SerialNumber NVARCHAR(100) NOT NULL);
INSERT @Serials (MabaID, SerialNumber) VALUES
    (N'21-604-1', N'20611080'),
    /* PR #167 review: the two she named in 39290, set only if the base record differs (leading zeros aside) */
    (N'21-488', N'20610943'), (N'31-68', N'20664680');

DECLARE @RunStamp DATETIME2(0) = SYSDATETIME();

/* quantities, units and the logger class by NAME: ids differ (°C is 5 on PROD, 4 on STAGE) */
DECLARE @QtyC  INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE NameEn = NCHAR(176) + N'C' AND IsDeleted = 0 ORDER BY ID);
DECLARE @QtyRH INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE NameEn = N'%RH' AND IsDeleted = 0 ORDER BY ID);
DECLARE @UnitC  INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits WHERE ShortNameEn = NCHAR(176) + N'C' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);
DECLARE @UnitRH INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits WHERE ShortNameEn = N'%RH' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);
DECLARE @LoggerClass INT = (SELECT TOP (1) Id FROM dbo.MeasurementDevicesMainClasses WHERE NameEnglish = N'Data logger' ORDER BY Id);
IF @QtyC IS NULL OR @QtyRH IS NULL OR @UnitC IS NULL OR @UnitRH IS NULL OR @LoggerClass IS NULL
    THROW 51190, N'Could not resolve the degC / percent RH quantity, unit or the Data logger class by name.', 1;

/* ---- the link and certificate columns that point at a device ---------------------------------- */
DECLARE @Src TABLE (Tbl SYSNAME, Col SYSNAME, PRIMARY KEY (Tbl, Col));
INSERT @Src (Tbl, Col) VALUES
    (N'SensorToLoggerRelation',                N'LoggerMeasurementDeviceId'),
    (N'SensorToLoggerRelation',                N'SensorMeasurementDeviceId'),
    (N'ChannelsToSensorRelation',              N'LoggerMeasurementDeviceId'),
    (N'ChannelsToSensorRelation',              N'SensorMeasurementDeviceId'),
    (N'MeasurmentDeviceToOrderDetailsItems',   N'LoggerMeasurementDeviceId'),
    (N'MeasurmentDeviceToOrderDetailsItems',   N'SensorMeasurementDeviceId'),
    (N'MeasurmentPointsToOrderDetailsItems',   N'SensorMeasurementDeviceId'),
    (N'MeasurmentPointsToCalibrationCycles',   N'SensorMeasurementDeviceId'),
    (N'MeasurementDevicesToOrderHeaders',      N'MeasurementDeviceId'),
    (N'CarsToEquipment',                       N'MeasurementDeviceId'),
    (N'LoggerOwnershipTransfer',               N'LoggerMeasurementDeviceId'),
    (N'MeasurementDevicesCorrections',         N'MeasurementDevicesId'),
    (N'MeasurementDevicesHumidityCorrections', N'MeasurementDevicesId'),
    (N'ConversionParameters',                  N'MeasurementDevicesId'),
    (N'DeviceCorrectionSets',                  N'MeasurementDevicesId'),
    (N'LoggerStationComPort',                  N'LoggerMeasurementDeviceId'),   -- MBA-1122
    (N'LoggerLastStation',                     N'LoggerMeasurementDeviceId');   -- MBA-1071 (moved only where the table exists)

/* history columns: counted as known, never moved */
DECLARE @Hist TABLE (Tbl SYSNAME, Col SYSNAME, PRIMARY KEY (Tbl, Col));
INSERT @Hist (Tbl, Col) VALUES
    (N'DeviceCorrectionSets',    N'LegacyMeasurementDevicesId'),
    (N'MeasurementDeviceRanges', N'MeasurementDevicesId'),
    (N'MeasurementDeviceRanges', N'LegacyMeasurementDevicesId');

DECLARE @UnknownFks NVARCHAR(MAX) =
(
    SELECT STRING_AGG(OBJECT_NAME(fk.parent_object_id) + N'.' + COL_NAME(fkc.parent_object_id, fkc.parent_column_id), N', ')
    FROM sys.foreign_keys AS fk
    JOIN sys.foreign_key_columns AS fkc ON fkc.constraint_object_id = fk.object_id
    WHERE fk.referenced_object_id = OBJECT_ID(N'dbo.MeasurementDevices')
      AND NOT EXISTS (SELECT 1 FROM @Src AS s WHERE s.Tbl = OBJECT_NAME(fk.parent_object_id)
                                               AND s.Col = COL_NAME(fkc.parent_object_id, fkc.parent_column_id))
      AND NOT EXISTS (SELECT 1 FROM @Hist AS h WHERE h.Tbl = OBJECT_NAME(fk.parent_object_id)
                                                AND h.Col = COL_NAME(fkc.parent_object_id, fkc.parent_column_id))
);
IF @UnknownFks IS NOT NULL
BEGIN
    DECLARE @FkMsg NVARCHAR(2000) = CONCAT(N'Foreign keys to MeasurementDevices this script does not move: ', @UnknownFks);
    THROW 51191, @FkMsg, 1;
END

/* ---- the records to merge ------------------------------------------------------------------- */
CREATE TABLE #Rec
(
    RecId        INT PRIMARY KEY,
    MabaID       NVARCHAR(50) COLLATE DATABASE_DEFAULT NOT NULL,
    Base         NVARCHAR(50) COLLATE DATABASE_DEFAULT NOT NULL,
    DevQty       INT NULL,
    CertQtyCount INT NOT NULL,
    Qty          INT NULL,
    Listed       BIT NOT NULL      -- a 21- / 31- record from @Bases / @Pairs
);
INSERT #Rec (RecId, MabaID, Base, DevQty, CertQtyCount, Qty, Listed)
SELECT md.ID, md.MabaID, COALESCE(pr.Device, LEFT(md.MabaID, LEN(md.MabaID) - 2)), md.MeasurementId, c.N,
       CASE WHEN c.N = 1 THEN c.OneQty
            /* @RetireCerts: its certificates are set aside, so its suffix says what it is */
            WHEN c.N = 0 AND rc.MabaID IS NOT NULL THEN sfx.Qty
            WHEN c.N = 0 THEN COALESCE(md.MeasurementId,
                 /* 2026-12-23: a listed 21- / 31- record with no quantity and no certificate (see the header) */
                 IIF(l.Listed = 1, sfx.Qty, NULL)) END,
       l.Listed
FROM dbo.MeasurementDevices AS md
LEFT JOIN @Pairs AS pr ON pr.MabaID = md.MabaID
LEFT JOIN @RetireCerts AS rc ON rc.MabaID = md.MabaID
CROSS APPLY (SELECT Listed = CAST(IIF(pr.MabaID IS NOT NULL
                                      OR LEFT(md.MabaID, LEN(md.MabaID) - 2) IN (SELECT Base FROM @Bases), 1, 0) AS BIT)) AS l
CROSS APPLY (SELECT Qty = CASE RIGHT(md.MabaID, 2) WHEN N'-1' THEN @QtyC WHEN N'-3' THEN @QtyC
                                                   WHEN N'-2' THEN @QtyRH WHEN N'-4' THEN @QtyRH END) AS sfx
CROSS APPLY (SELECT N = COUNT(DISTINCT s.MeasurementId), OneQty = MIN(s.MeasurementId)
             FROM dbo.DeviceCorrectionSets AS s
             WHERE s.MeasurementDevicesId = md.ID AND s.IsDeleted = 0
               AND rc.MabaID IS NULL) AS c
WHERE md.IsDeleted = 0
  AND (pr.MabaID IS NOT NULL
       OR md.MabaID LIKE N'%-[12]'
          AND (LEFT(md.MabaID, LEN(md.MabaID) - 2) LIKE N'30-[0-9]%'
               AND LEFT(md.MabaID, LEN(md.MabaID) - 2) NOT LIKE N'30-%[^0-9]%'
               OR LEFT(md.MabaID, LEN(md.MabaID) - 2) IN (SELECT Base FROM @Bases)))
  /* PR #167 review: a record that already has ranges is merged. A probe of @Pairs stays active
     under its listed number, so without this a re-run would merge it again into itself. */
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS mr0
                  WHERE mr0.MeasurementDevicesId = md.ID AND mr0.IsDeleted = 0);

/* ---- per base number: survivor or refusal --------------------------------------------------- */
CREATE TABLE #Grp
(
    Base      NVARCHAR(50) COLLATE DATABASE_DEFAULT PRIMARY KEY,
    BaseId    INT NULL,          -- the active record with the base number
    Survivor  INT NULL,
    Renamed   BIT NOT NULL DEFAULT 0,
    Refusal   NVARCHAR(200) NULL
);
INSERT #Grp (Base, BaseId)
SELECT r.Base, (SELECT TOP (1) b.ID FROM dbo.MeasurementDevices AS b
                WHERE b.MabaID = r.Base AND b.IsDeleted = 0 ORDER BY b.ID)
FROM #Rec AS r GROUP BY r.Base;

UPDATE g SET Refusal = N'a record has certificates of more than one quantity'
FROM #Grp AS g WHERE EXISTS (SELECT 1 FROM #Rec AS r WHERE r.Base = g.Base AND r.CertQtyCount > 1);

UPDATE g SET Refusal = N'a record''s quantity is not degC or percent RH'
FROM #Grp AS g WHERE g.Refusal IS NULL
  AND EXISTS (SELECT 1 FROM #Rec AS r WHERE r.Base = g.Base AND (r.Qty IS NULL OR r.Qty NOT IN (@QtyC, @QtyRH)));

UPDATE g SET Refusal = N'two records have the same quantity'
FROM #Grp AS g WHERE g.Refusal IS NULL
  AND EXISTS (SELECT 1 FROM #Rec AS r WHERE r.Base = g.Base GROUP BY r.Qty HAVING COUNT(*) > 1);

UPDATE g SET Refusal = N'the base record already has a certificate of a quantity a record brings'
FROM #Grp AS g WHERE g.Refusal IS NULL AND g.BaseId IS NOT NULL
  AND EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS s JOIN #Rec AS r ON r.Base = g.Base AND r.Qty = s.MeasurementId
              WHERE s.MeasurementDevicesId = g.BaseId AND s.IsDeleted = 0
                /* a probe of @Pairs IS its base record: its own certificates do not collide */
                AND r.RecId <> g.BaseId);

/* PR #83 review: a bad range would break CK_MeasurementDeviceRanges_Range and abort the whole run */
UPDATE g SET Refusal = N'a record''s work range has its minimum above its maximum'
FROM #Grp AS g WHERE g.Refusal IS NULL
  AND EXISTS (SELECT 1 FROM #Rec AS r JOIN dbo.MeasurementDevices AS md ON md.ID = r.RecId
              WHERE r.Base = g.Base AND md.WorkRangeMin > md.WorkRangeMax);

/* PR #83 review: a logger-sensor link between two records of one group (or the base record) would
   become a link from the merged device to itself. None exists on STAGE or PROD (2026-12-02); if
   one appears, someone has to decide what it meant. */
UPDATE g SET Refusal = N'a logger-sensor link joins two records of this device'
FROM #Grp AS g WHERE g.Refusal IS NULL
  AND EXISTS (SELECT 1
              FROM (SELECT LoggerMeasurementDeviceId AS L, SensorMeasurementDeviceId AS S FROM dbo.SensorToLoggerRelation
                    UNION ALL SELECT LoggerMeasurementDeviceId, SensorMeasurementDeviceId FROM dbo.ChannelsToSensorRelation
                    UNION ALL SELECT LoggerMeasurementDeviceId, SensorMeasurementDeviceId FROM dbo.MeasurmentDeviceToOrderDetailsItems) AS k
              WHERE (k.L = g.BaseId OR k.L IN (SELECT RecId FROM #Rec WHERE Base = g.Base))
                AND (k.S = g.BaseId OR k.S IN (SELECT RecId FROM #Rec WHERE Base = g.Base)));

UPDATE g SET Survivor = COALESCE(g.BaseId,
                                 (SELECT TOP (1) r.RecId FROM #Rec AS r WHERE r.Base = g.Base
                                  ORDER BY IIF(r.Qty = @QtyC, 0, 1), r.RecId)),
             Renamed  = IIF(g.BaseId IS NULL, 1, 0)
FROM #Grp AS g WHERE g.Refusal IS NULL;

CREATE TABLE #Plan
(
    RecId     INT PRIMARY KEY,
    Survivor  INT NULL,
    Action    NVARCHAR(20) NOT NULL
);
INSERT #Plan (RecId, Survivor, Action)
SELECT r.RecId, g.Survivor,
       CASE WHEN g.Refusal IS NOT NULL THEN N'REFUSED'
            WHEN r.RecId = g.Survivor THEN IIF(g.Renamed = 1, N'KEEP+RENAME', N'KEEP')
            ELSE N'RETIRE' END
FROM #Rec AS r JOIN #Grp AS g ON g.Base = r.Base;

/* ---- refuse a base whose moved links would duplicate a live link (PR #83 review) -------------
   After the move a row keeps its other columns and gets the survivor's id, so two rows that
   differed only in which record of the device they named become equal: a logger holding both
   30-1000-1 and 30-1000-2 would hold 30-1000 twice, an order item would list it twice (with a
   degC and a percent RH unit), and AssignMeasurmentDeviceToOrderDetailsItems' "already assigned"
   guard would fire. No unique index catches it. Which row is right is a decision (units differ),
   so the base is refused, not cleaned up silently; only groups that include a MOVED row count, so
   duplicates that already exist are left alone. 2026-12-02: none on STAGE or PROD for 30-;
   STAGE has links on 21-486 / 21-620 / 31-4 among the 21-/31- candidates. */
SELECT FromId = p.RecId, ToId = p.Survivor INTO #Map FROM #Plan AS p WHERE p.Action = N'RETIRE';
DECLARE @Dup TABLE (FromId INT, Tbl SYSNAME);

INSERT @Dup SELECT k.FromId, N'SensorToLoggerRelation' FROM (
    SELECT FromId = COALESCE(ms.FromId, ml.FromId),
           N = COUNT(*) OVER (PARTITION BY COALESCE(ms.ToId, x.SensorMeasurementDeviceId), COALESCE(ml.ToId, x.LoggerMeasurementDeviceId))
    FROM dbo.SensorToLoggerRelation AS x
    LEFT JOIN #Map AS ms ON ms.FromId = x.SensorMeasurementDeviceId
    LEFT JOIN #Map AS ml ON ml.FromId = x.LoggerMeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'ChannelsToSensorRelation' FROM (
    SELECT FromId = COALESCE(ms.FromId, ml.FromId),
           N = COUNT(*) OVER (PARTITION BY COALESCE(ms.ToId, x.SensorMeasurementDeviceId), COALESCE(ml.ToId, x.LoggerMeasurementDeviceId), x.ChannelNumber)
    FROM dbo.ChannelsToSensorRelation AS x
    LEFT JOIN #Map AS ms ON ms.FromId = x.SensorMeasurementDeviceId
    LEFT JOIN #Map AS ml ON ml.FromId = x.LoggerMeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'MeasurmentDeviceToOrderDetailsItems' FROM (
    SELECT FromId = COALESCE(ms.FromId, ml.FromId),
           N = COUNT(*) OVER (PARTITION BY x.OrderDetailsItemId, COALESCE(ms.ToId, x.SensorMeasurementDeviceId), COALESCE(ml.ToId, x.LoggerMeasurementDeviceId))
    FROM dbo.MeasurmentDeviceToOrderDetailsItems AS x
    LEFT JOIN #Map AS ms ON ms.FromId = x.SensorMeasurementDeviceId
    LEFT JOIN #Map AS ml ON ml.FromId = x.LoggerMeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'MeasurementDevicesToOrderHeaders' FROM (
    SELECT FromId = m.FromId, N = COUNT(*) OVER (PARTITION BY x.OrderWorkPlanId, COALESCE(m.ToId, x.MeasurementDeviceId))
    FROM dbo.MeasurementDevicesToOrderHeaders AS x LEFT JOIN #Map AS m ON m.FromId = x.MeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'CarsToEquipment' FROM (
    SELECT FromId = m.FromId, N = COUNT(*) OVER (PARTITION BY x.CarId, COALESCE(m.ToId, x.MeasurementDeviceId))
    FROM dbo.CarsToEquipment AS x LEFT JOIN #Map AS m ON m.FromId = x.MeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'MeasurmentPointsToOrderDetailsItems' FROM (
    SELECT FromId = m.FromId,
           N = COUNT(*) OVER (PARTITION BY x.OrderDetailsItemId, COALESCE(m.ToId, x.SensorMeasurementDeviceId), x.ChannelNumber, x.MeasurmentPointName)
    FROM dbo.MeasurmentPointsToOrderDetailsItems AS x LEFT JOIN #Map AS m ON m.FromId = x.SensorMeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

INSERT @Dup SELECT k.FromId, N'MeasurmentPointsToCalibrationCycles' FROM (
    SELECT FromId = m.FromId,
           N = COUNT(*) OVER (PARTITION BY x.OrderDetailsItemId, x.CalibrationCycleStartDate, COALESCE(m.ToId, x.SensorMeasurementDeviceId), x.ChannelNumber, x.MeasurmentPointName)
    FROM dbo.MeasurmentPointsToCalibrationCycles AS x LEFT JOIN #Map AS m ON m.FromId = x.SensorMeasurementDeviceId
    WHERE x.IsDeleted = 0) AS k WHERE k.N > 1 AND k.FromId IS NOT NULL;

/* ---- unique keys that include a device column and count deleted rows too (2026-12-23) ---------
   Every row of these tables, with its key (K1..K3 = the row's own key, as it is now) and the key it
   would have after the move (NewKey). A DELETED row that would share its new key with another row
   stays on the retired record (#Stay; history, nothing is lost). A LIVE row that would share it with
   a row that does not stay refuses its base, like the live duplicates above. Without this, the
   database itself refused the move and aborted the whole run (21-540, STAGE 2026-12-23). */
CREATE TABLE #K (Tbl SYSNAME, K1 INT, K2 INT, K3 NVARCHAR(50), NewKey NVARCHAR(200), IsDeleted BIT, FromId INT);
CREATE TABLE #Stay (Tbl SYSNAME, K1 INT, K2 INT, K3 NVARCHAR(50));

INSERT #K   /* PK: LoggerMeasurementDeviceId, SensorMeasurementDeviceId, CreateDate */
SELECT N'SensorToLoggerRelation', x.LoggerMeasurementDeviceId, x.SensorMeasurementDeviceId, CONVERT(NVARCHAR(50), x.CreateDate, 126),
       CONCAT(COALESCE(ml.ToId, x.LoggerMeasurementDeviceId), N'|', COALESCE(ms.ToId, x.SensorMeasurementDeviceId), N'|', CONVERT(NVARCHAR(50), x.CreateDate, 126)),
       x.IsDeleted, COALESCE(ms.FromId, ml.FromId)
FROM dbo.SensorToLoggerRelation AS x
LEFT JOIN #Map AS ms ON ms.FromId = x.SensorMeasurementDeviceId
LEFT JOIN #Map AS ml ON ml.FromId = x.LoggerMeasurementDeviceId;

INSERT #K   /* PK: SensorMeasurementDeviceId, LoggerMeasurementDeviceId, ChannelNumber */
SELECT N'ChannelsToSensorRelation', x.SensorMeasurementDeviceId, x.LoggerMeasurementDeviceId, CAST(x.ChannelNumber AS NVARCHAR(50)),
       CONCAT(COALESCE(ms.ToId, x.SensorMeasurementDeviceId), N'|', COALESCE(ml.ToId, x.LoggerMeasurementDeviceId), N'|', x.ChannelNumber),
       x.IsDeleted, COALESCE(ms.FromId, ml.FromId)
FROM dbo.ChannelsToSensorRelation AS x
LEFT JOIN #Map AS ms ON ms.FromId = x.SensorMeasurementDeviceId
LEFT JOIN #Map AS ml ON ml.FromId = x.LoggerMeasurementDeviceId;

INSERT #K   /* PK: MeasurementDeviceId, CarId, CreatedDate */
SELECT N'CarsToEquipment', x.MeasurementDeviceId, x.CarId, CONVERT(NVARCHAR(50), x.CreatedDate, 126),
       CONCAT(COALESCE(m.ToId, x.MeasurementDeviceId), N'|', x.CarId, N'|', CONVERT(NVARCHAR(50), x.CreatedDate, 126)),
       x.IsDeleted, m.FromId
FROM dbo.CarsToEquipment AS x LEFT JOIN #Map AS m ON m.FromId = x.MeasurementDeviceId;

IF OBJECT_ID(N'dbo.LoggerStationComPort', N'U') IS NOT NULL
    EXEC sys.sp_executesql N'   /* unique: LoggerMeasurementDeviceId, WorkstationName; no deleted rows */
    INSERT #K
    SELECT N''LoggerStationComPort'', x.LoggerStationComPortId, 0, N'''',
           CONCAT(COALESCE(m.ToId, x.LoggerMeasurementDeviceId), N''|'', x.WorkstationName), 0, m.FromId
    FROM dbo.LoggerStationComPort AS x LEFT JOIN #Map AS m ON m.FromId = x.LoggerMeasurementDeviceId;';

IF OBJECT_ID(N'dbo.LoggerLastStation', N'U') IS NOT NULL
    EXEC sys.sp_executesql N'   /* MBA-1071, PK: LoggerMeasurementDeviceId (one row per logger); no deleted rows */
    INSERT #K
    SELECT N''LoggerLastStation'', x.LoggerMeasurementDeviceId, 0, N'''',
           CAST(COALESCE(m.ToId, x.LoggerMeasurementDeviceId) AS NVARCHAR(200)), 0, m.FromId
    FROM dbo.LoggerLastStation AS x LEFT JOIN #Map AS m ON m.FromId = x.LoggerMeasurementDeviceId;';

CREATE INDEX IX_K ON #K (Tbl, NewKey);

INSERT #Stay (Tbl, K1, K2, K3)
SELECT k.Tbl, k.K1, k.K2, k.K3
FROM #K AS k
WHERE k.FromId IS NOT NULL AND k.IsDeleted = 1
  AND EXISTS (SELECT 1 FROM #K AS o WHERE o.Tbl = k.Tbl AND o.NewKey = k.NewKey
                                      AND NOT (o.K1 = k.K1 AND o.K2 = k.K2 AND o.K3 = k.K3));

INSERT @Dup (FromId, Tbl)
SELECT DISTINCT k.FromId, k.Tbl + N' (key)'
FROM #K AS k
WHERE k.FromId IS NOT NULL AND k.IsDeleted = 0
  AND EXISTS (SELECT 1 FROM #K AS o
              WHERE o.Tbl = k.Tbl AND o.NewKey = k.NewKey AND NOT (o.K1 = k.K1 AND o.K2 = k.K2 AND o.K3 = k.K3)
                AND NOT EXISTS (SELECT 1 FROM #Stay AS st WHERE st.Tbl = o.Tbl AND st.K1 = o.K1 AND st.K2 = o.K2 AND st.K3 = o.K3));

UPDATE g SET Refusal = LEFT(CONCAT(N'moving its links would duplicate a live link: ',
                                   (SELECT STRING_AGG(t.Tbl, N', ') FROM (SELECT DISTINCT d.Tbl FROM @Dup AS d
                                     JOIN #Rec AS r ON r.RecId = d.FromId WHERE r.Base = g.Base) AS t)), 200),
             Survivor = NULL, Renamed = 0
FROM #Grp AS g
WHERE g.Refusal IS NULL
  AND EXISTS (SELECT 1 FROM @Dup AS d JOIN #Rec AS r ON r.RecId = d.FromId WHERE r.Base = g.Base);

UPDATE p SET Action = N'REFUSED', Survivor = NULL
FROM #Plan AS p JOIN #Rec AS r ON r.RecId = p.RecId JOIN #Grp AS g ON g.Base = r.Base
WHERE g.Refusal IS NOT NULL;

/* ---- the ranges ----------------------------------------------------------------------------- */
SELECT Survivor = p.Survivor, r.Qty,
       /* a listed probe's 0 to 1 is its analog range in volts; the range takes its digital 0-100
          (Nofar, Jira 39311; the analog range and alerts by reading path are MBA-801) */
       RangeMin = IIF(r.Listed = 1 AND md.WorkRangeMax = 1 AND md.WorkRangeMin IN (0, -273.15), 0,   md.WorkRangeMin),
       RangeMax = IIF(r.Listed = 1 AND md.WorkRangeMax = 1 AND md.WorkRangeMin IN (0, -273.15), 100, md.WorkRangeMax),
       UnitId = IIF(r.Qty = @QtyC, @UnitC, @UnitRH),
       Resolution = CAST(md.Resolution AS NUMERIC(18, 6)),
       md.AllowMinOutOfRange, md.AllowMaxOutOfRange, md.CalibrationDate, md.NextCalibration,
       /* PR #167 review: the record's resolution in decimal places (MBA-843) goes with its range */
       md.DefaultDecimalPlaces, md.HighestDecimalPlaces,
       /* a record that keeps its own number (a probe of @Pairs) has no old number */
       LegacyMabaID = IIF(r.MabaID = r.Base, NULL, r.MabaID), LegacyId = r.RecId
INTO #Rng
FROM #Rec AS r
JOIN #Plan AS p ON p.RecId = r.RecId AND p.Action <> N'REFUSED'
JOIN dbo.MeasurementDevices AS md ON md.ID = r.RecId;

/* ---- result 1: the plan --------------------------------------------------------------------- */
SELECT RunStamp = @RunStamp, r.MabaID, p.Action,
       Quantity = m.NameEn, CertQuantities = r.CertQtyCount,
       Survivor = COALESCE(s.MabaID, N''), SurvivorBecomes = g.Base,
       RangeMin = rg.RangeMin, RangeMax = rg.RangeMax, g.Refusal
FROM #Rec AS r
JOIN #Plan AS p ON p.RecId = r.RecId
JOIN #Grp AS g ON g.Base = r.Base
LEFT JOIN dbo.Measurements AS m ON m.ID = r.Qty
LEFT JOIN dbo.MeasurementDevices AS s ON s.ID = p.Survivor
LEFT JOIN #Rng AS rg ON rg.LegacyId = r.RecId
ORDER BY CASE p.Action WHEN N'REFUSED' THEN 0 ELSE 1 END, r.Base, r.MabaID;

/* ---- result 2: every device row this run changes, as it is BEFORE the run (the UNDO source).
   Keyed by MabaID as well as ID, which differ between STAGE and PROD (PR #83 review). Save it. -- */
SELECT RunStamp = @RunStamp, Role = CASE WHEN g.Survivor = md.ID THEN N'SURVIVOR' ELSE N'RETIRED' END,
       md.ID, md.MabaID, md.MainClassId, md.MeasurementId,
       md.WorkRangeMin, md.WorkRangeMax, md.WorkRangeUnitId, md.WorkRangeMin2, md.WorkRangeMax2, md.WorkRangeUnitId2,
       md.CalibrationDate, md.NextCalibration, md.SerialNumber, md.DefaultDecimalPlaces, md.HighestDecimalPlaces,
       md.UpdateDate, md.Note
FROM dbo.MeasurementDevices AS md
JOIN #Grp AS g ON g.Refusal IS NULL
              AND (md.ID = g.Survivor
                   OR md.ID IN (SELECT p.RecId FROM #Plan AS p JOIN #Rec AS r ON r.RecId = p.RecId
                                WHERE r.Base = g.Base AND p.Action = N'RETIRE'))
ORDER BY g.Base, md.MabaID;

/* ---- the writes: always run, committed only with @Apply = 1 ---------------------------------- */
CREATE TABLE #MoveLog
(
    Tbl    SYSNAME,
    Col    SYSNAME,
    Pk     NVARCHAR(200) NULL,
    FromId INT,
    ToId   INT
);
DECLARE @Moved TABLE (Tbl SYSNAME, Col SYSNAME, N INT, Pks NVARCHAR(MAX));
DECLARE @Totals TABLE (Merged INT, Renamed INT, Retired INT, Ranges INT, Refused INT, MovedRows INT,
                       HistoryRowsKept INT, SerialsSet INT);

BEGIN TRANSACTION;

    /* @RetireCerts: their certificates become inactive (kept); logged for the undo */
    UPDATE s SET IsDeleted = 1
    OUTPUT N'DeviceCorrectionSets', N'IsDeleted (retired)', CAST(inserted.DeviceCorrectionSetId AS NVARCHAR(50)),
           inserted.MeasurementDevicesId, 0
    INTO #MoveLog (Tbl, Col, Pk, FromId, ToId)
    FROM dbo.DeviceCorrectionSets AS s
    JOIN #Rec AS r ON r.RecId = s.MeasurementDevicesId
    JOIN @RetireCerts AS rc ON rc.MabaID = r.MabaID
    JOIN #Plan AS p ON p.RecId = r.RecId AND p.Action = N'RETIRE'
    WHERE s.IsDeleted = 0;

    /* certificates remember the record they were entered on */
    UPDATE s SET LegacyMeasurementDevicesId = s.MeasurementDevicesId
    FROM dbo.DeviceCorrectionSets AS s
    JOIN #Plan AS p ON p.RecId = s.MeasurementDevicesId AND p.Action = N'RETIRE'
    WHERE s.LegacyMeasurementDevicesId IS NULL;

    /* move every link and certificate row of a retired record onto its survivor */
    DECLARE @Tbl SYSNAME, @Col SYSNAME, @Pk SYSNAME, @Sql NVARCHAR(MAX);
    DECLARE src CURSOR LOCAL FAST_FORWARD FOR SELECT Tbl, Col FROM @Src;
    OPEN src;
    FETCH NEXT FROM src INTO @Tbl, @Col;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF COL_LENGTH(N'dbo.' + @Tbl, @Col) IS NOT NULL
        BEGIN
            SET @Pk = (SELECT TOP (1) c.name
                       FROM sys.indexes AS i
                       JOIN sys.index_columns AS ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
                       JOIN sys.columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                       WHERE i.object_id = OBJECT_ID(N'dbo.' + @Tbl) AND i.is_primary_key = 1
                         AND (SELECT COUNT(*) FROM sys.index_columns AS k
                              WHERE k.object_id = i.object_id AND k.index_id = i.index_id) = 1);
            /* no single-column primary key (the measurement-point tables): the identity column */
            SET @Pk = COALESCE(@Pk, (SELECT TOP (1) name FROM sys.identity_columns
                                     WHERE object_id = OBJECT_ID(N'dbo.' + @Tbl)));
            SET @Sql = N'UPDATE x SET ' + QUOTENAME(@Col) + N' = p.Survivor
                         OUTPUT N''' + @Tbl + N''', N''' + @Col + N''', '
                       /* PR #167 review: tables with a composite key and no identity log their whole key,
                          as it is after the move, so the undo can find the row */
                       + CASE @Tbl
                           WHEN N'SensorToLoggerRelation'   THEN N'CONCAT(inserted.LoggerMeasurementDeviceId, N''|'', inserted.SensorMeasurementDeviceId, N''|'', CONVERT(NVARCHAR(50), inserted.CreateDate, 126))'
                           WHEN N'ChannelsToSensorRelation' THEN N'CONCAT(inserted.SensorMeasurementDeviceId, N''|'', inserted.LoggerMeasurementDeviceId, N''|'', inserted.ChannelNumber)'
                           WHEN N'CarsToEquipment'          THEN N'CONCAT(inserted.MeasurementDeviceId, N''|'', inserted.CarId, N''|'', CONVERT(NVARCHAR(50), inserted.CreatedDate, 126))'
                           ELSE CASE WHEN @Pk IS NULL THEN N'NULL' ELSE N'CAST(inserted.' + QUOTENAME(@Pk) + N' AS NVARCHAR(200))' END
                         END
                       + N', deleted.' + QUOTENAME(@Col) + N', inserted.' + QUOTENAME(@Col) + N'
                         INTO #MoveLog (Tbl, Col, Pk, FromId, ToId)
                         FROM dbo.' + QUOTENAME(@Tbl) + N' AS x
                         JOIN #Plan AS p ON p.RecId = x.' + QUOTENAME(@Col) + N' AND p.Action = N''RETIRE''
                         WHERE 1 = 1'
                       /* deleted history rows that would collide on a key stay where they are (see #Stay) */
                       + CASE @Tbl
                           WHEN N'SensorToLoggerRelation' THEN N' AND NOT EXISTS (SELECT 1 FROM #Stay AS st WHERE st.Tbl = N''SensorToLoggerRelation''
                                 AND st.K1 = x.LoggerMeasurementDeviceId AND st.K2 = x.SensorMeasurementDeviceId AND st.K3 = CONVERT(NVARCHAR(50), x.CreateDate, 126))'
                           WHEN N'ChannelsToSensorRelation' THEN N' AND NOT EXISTS (SELECT 1 FROM #Stay AS st WHERE st.Tbl = N''ChannelsToSensorRelation''
                                 AND st.K1 = x.SensorMeasurementDeviceId AND st.K2 = x.LoggerMeasurementDeviceId AND st.K3 = CAST(x.ChannelNumber AS NVARCHAR(50)))'
                           WHEN N'CarsToEquipment' THEN N' AND NOT EXISTS (SELECT 1 FROM #Stay AS st WHERE st.Tbl = N''CarsToEquipment''
                                 AND st.K1 = x.MeasurementDeviceId AND st.K2 = x.CarId AND st.K3 = CONVERT(NVARCHAR(50), x.CreatedDate, 126))'
                           /* PR #167 review: @RetireCerts' sets stay on the record they were entered on. On
                              the survivor they would keep their MABA 2000 SourceCorVersion, and the hourly
                              sync could append a later degC certificate of the same version to them. */
                           WHEN N'DeviceCorrectionSets' THEN N' AND NOT EXISTS (SELECT 1 FROM #MoveLog AS ml WHERE ml.Col = N''IsDeleted (retired)''
                                 AND ml.Pk = CAST(x.DeviceCorrectionSetId AS NVARCHAR(200)))'
                           ELSE N'' END
                       + N';';
            EXEC sys.sp_executesql @Sql;
        END
        FETCH NEXT FROM src INTO @Tbl, @Col;
    END
    CLOSE src; DEALLOCATE src;

    /* retire the merged records (before the rename, so a base number is never active twice) */
    UPDATE md SET IsDeleted = 1, RemoveDate = @RunStamp, UpdateDate = @RunStamp
    FROM dbo.MeasurementDevices AS md
    JOIN #Plan AS p ON p.RecId = md.ID AND p.Action = N'RETIRE';

    /* rename the survivors that had no base record */
    UPDATE md SET MabaID = g.Base,
                  Note = LEFT(CONCAT(N'MBA-1019: was ', md.MabaID, CASE WHEN md.Note IS NOT NULL THEN N' | ' END, md.Note), 4000)
    FROM dbo.MeasurementDevices AS md
    JOIN #Grp AS g ON g.Survivor = md.ID AND g.Renamed = 1;

    INSERT dbo.MeasurementDeviceRanges
        (MeasurementDevicesId, MeasurementId, RangeMin, RangeMax, UnitId, Resolution,
         AllowMinOutOfRange, AllowMaxOutOfRange, CalibrationDate, NextCalibration,
         DefaultDecimalPlaces, HighestDecimalPlaces,
         LegacyMabaID, LegacyMeasurementDevicesId, CreateDate, IsDeleted)
    SELECT Survivor, Qty, RangeMin, RangeMax, UnitId, Resolution,
           AllowMinOutOfRange, AllowMaxOutOfRange, CalibrationDate, NextCalibration,
           DefaultDecimalPlaces, HighestDecimalPlaces,
           LegacyMabaID, LegacyId, @RunStamp, 0
    FROM #Rng;

    /* the survivor record, derived from its ranges */
    UPDATE md SET
        MainClassId     = CASE WHEN g.Base LIKE N'30-%' THEN @LoggerClass
                               ELSE COALESCE(md.MainClassId, (SELECT TOP (1) x.MainClassId FROM dbo.MeasurementDevices AS x
                                                             JOIN #Rec AS r ON r.RecId = x.ID
                                                             WHERE r.Base = g.Base AND x.MainClassId IS NOT NULL
                                                             ORDER BY x.ID)) END,
        MeasurementId   = IIF(t.Qty IS NOT NULL, @QtyC, @QtyRH),
        WorkRangeMin    = IIF(t.Qty IS NOT NULL, t.RangeMin, h.RangeMin),
        WorkRangeMax    = IIF(t.Qty IS NOT NULL, t.RangeMax, h.RangeMax),
        WorkRangeUnitId = IIF(t.Qty IS NOT NULL, @UnitC, @UnitRH),
        WorkRangeMin2   = IIF(t.Qty IS NOT NULL, h.RangeMin, NULL),
        WorkRangeMax2   = IIF(t.Qty IS NOT NULL, h.RangeMax, NULL),
        WorkRangeUnitId2 = IIF(t.Qty IS NOT NULL AND h.Qty IS NOT NULL, @UnitRH, NULL),
        CalibrationDate = COALESCE(d.LastCal, md.CalibrationDate),
        NextCalibration = COALESCE(d.NextCal, md.NextCalibration),
        /* PR #167 review, as dbo.ImportInstrumentPrecisionFromKyulan derives them (MBA-843): the
           default of the Temperature range, else of the only range; the highest of all ranges */
        /* PR #167 review: the two can come from different sources; a default above the highest would
           break CK_MeasurementDevices_DecimalPlaces and abort the run, so the device then keeps its
           own two values (the import skips that case too, as a conflict) */
        DefaultDecimalPlaces = IIF(dp.Def > dp.High, md.DefaultDecimalPlaces, dp.Def),
        HighestDecimalPlaces = IIF(dp.Def > dp.High, md.HighestDecimalPlaces, dp.High),
        UpdateDate      = @RunStamp
    FROM dbo.MeasurementDevices AS md
    JOIN #Grp AS g ON g.Survivor = md.ID
    OUTER APPLY (SELECT TOP (1) Qty, RangeMin, RangeMax, DefaultDecimalPlaces FROM #Rng WHERE Survivor = md.ID AND Qty = @QtyC) AS t
    OUTER APPLY (SELECT TOP (1) Qty, RangeMin, RangeMax, DefaultDecimalPlaces FROM #Rng WHERE Survivor = md.ID AND Qty = @QtyRH) AS h
    OUTER APPLY (SELECT LastCal = MAX(CalibrationDate), NextCal = MAX(NextCalibration),
                        TopHighest = MAX(HighestDecimalPlaces), N = COUNT(*)
                 FROM #Rng WHERE Survivor = md.ID) AS d
    CROSS APPLY (SELECT Def  = COALESCE(IIF(t.Qty IS NOT NULL, t.DefaultDecimalPlaces, IIF(d.N = 1, h.DefaultDecimalPlaces, NULL)),
                                        md.DefaultDecimalPlaces),
                        High = COALESCE(d.TopHighest, md.HighestDecimalPlaces)) AS dp;

    /* serial numbers Nofar named (@Serials), on merged devices only; result 2 holds the old ones.
       Leading zeros do not count: 21-488 is stored as 0020610943 and stays so. */
    UPDATE md SET SerialNumber = s.SerialNumber, UpdateDate = @RunStamp
    FROM dbo.MeasurementDevices AS md
    JOIN #Grp AS g ON g.Survivor = md.ID
    JOIN @Serials AS s ON s.MabaID = md.MabaID
    WHERE md.SerialNumber IS NULL
       OR SUBSTRING(LTRIM(RTRIM(md.SerialNumber)), PATINDEX(N'%[^0]%', LTRIM(RTRIM(md.SerialNumber)) + N'.'), 100)
          <> SUBSTRING(s.SerialNumber, PATINDEX(N'%[^0]%', s.SerialNumber + N'.'), 100);
    DECLARE @SerialsSet INT = @@ROWCOUNT;

    /* checks that fail if the merge went wrong */
    IF EXISTS (SELECT 1 FROM #Rec AS r JOIN #Plan AS p ON p.RecId = r.RecId AND p.Action = N'RETIRE'
               JOIN dbo.MeasurementDevices AS md ON md.ID = r.RecId WHERE md.IsDeleted = 0)
        THROW 51192, N'A merged record is still active.', 1;
    IF EXISTS (SELECT 1 FROM #Rng AS g
               OUTER APPLY dbo.fnDeviceForMabaId(g.LegacyMabaID) AS f
               WHERE g.LegacyMabaID IS NOT NULL
                 AND (f.MeasurementDevicesId IS NULL OR f.MeasurementDevicesId <> g.Survivor OR f.MeasurementId <> g.Qty))
        THROW 51193, N'An old number does not resolve to its merged device and quantity.', 1;
    /* a probe of @Pairs keeps its number: it must still be its own, active number */
    IF EXISTS (SELECT 1 FROM #Grp AS g JOIN dbo.MeasurementDevices AS md ON md.ID = g.Survivor
               OUTER APPLY dbo.fnDeviceForMabaId(md.MabaID) AS f
               WHERE g.Base IN (SELECT Device FROM @Pairs)
                 AND (f.MeasurementDevicesId IS NULL OR f.MeasurementDevicesId <> g.Survivor OR f.ViaLegacyMabaID = 1))
        THROW 51195, N'A probe that keeps its number does not resolve to itself.', 1;
    IF EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS s
               JOIN #Plan AS p ON p.RecId = s.MeasurementDevicesId AND p.Action = N'RETIRE'
               WHERE NOT EXISTS (SELECT 1 FROM #MoveLog AS ml WHERE ml.Col = N'IsDeleted (retired)'
                                                              AND ml.Pk = CAST(s.DeviceCorrectionSetId AS NVARCHAR(200))))
        THROW 51194, N'A certificate is still on a retired record.', 1;

    INSERT @Moved (Tbl, Col, N, Pks)
    SELECT Tbl, Col, COUNT(*), STRING_AGG(CAST(CONCAT(Pk, N':', FromId) AS NVARCHAR(MAX)), N',')
    FROM #MoveLog GROUP BY Tbl, Col;

    INSERT @Totals
    SELECT (SELECT COUNT(*) FROM #Grp WHERE Refusal IS NULL),
           (SELECT COUNT(*) FROM #Grp WHERE Renamed = 1),
           (SELECT COUNT(*) FROM #Plan WHERE Action = N'RETIRE'),
           (SELECT COUNT(*) FROM #Rng),
           (SELECT COUNT(*) FROM #Grp WHERE Refusal IS NOT NULL),
           (SELECT COUNT(*) FROM #MoveLog WHERE Col <> N'IsDeleted (retired)'),
           /* deleted link rows left on their retired record (see #Stay), of groups that were merged */
           (SELECT COUNT(*) FROM #Stay AS st JOIN #K AS k ON k.Tbl = st.Tbl AND k.K1 = st.K1 AND k.K2 = st.K2 AND k.K3 = st.K3
                                             JOIN #Plan AS p ON p.RecId = k.FromId AND p.Action = N'RETIRE'),
           @SerialsSet;

IF @Apply = 1
    COMMIT TRANSACTION;
ELSE
    ROLLBACK TRANSACTION;

/* ---- results 3 and 4 ------------------------------------------------------------------------ */
SELECT Tbl, Col, MovedRows = N, KeysAndFromIds = Pks FROM @Moved ORDER BY Tbl, Col;
SELECT RunStamp = @RunStamp, Applied = @Apply, * FROM @Totals;

/* ---- result 5 (PR #167 review): listed numbers with no active record, or with only one -------
   A number missing on this database, already merged (after an apply), mistyped or retired is
   otherwise silent; a base with one record left is merged with a single range. */
SELECT Listed = N'@Bases', Number = b.Base, ActiveRecords = COUNT(md.ID),
       Note = IIF(COUNT(md.ID) = 0, N'no active -1 / -2 record (already merged, retired or missing)', N'only one record: one range')
FROM @Bases AS b
LEFT JOIN dbo.MeasurementDevices AS md ON md.IsDeleted = 0 AND md.MabaID IN (b.Base + N'-1', b.Base + N'-2')
GROUP BY b.Base HAVING COUNT(md.ID) < 2
UNION ALL
SELECT N'@Pairs', pr.MabaID, 0, N'no active record (already merged, retired or missing)'
FROM @Pairs AS pr
WHERE NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevices AS md WHERE md.MabaID = pr.MabaID AND md.IsDeleted = 0)
UNION ALL
SELECT N'@Serials', s.MabaID, 0, N'not a merged device of this run: serial not set'
FROM @Serials AS s
WHERE NOT EXISTS (SELECT 1 FROM #Grp AS g JOIN dbo.MeasurementDevices AS md ON md.ID = g.Survivor WHERE md.MabaID = s.MabaID)
ORDER BY 1, 2;
