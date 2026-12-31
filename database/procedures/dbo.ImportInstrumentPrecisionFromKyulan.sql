-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.ImportInstrumentPrecisionFromKyulan                                            MBA-843
    ---------------------------------------------------------------------------------------------
    Loads a master instrument's supported resolution - DefaultDecimalPlaces and
    HighestDecimalPlaces - from the legacy registry, kyulan.dbo.tblInstr (DefaultPrecision /
    HighestPrecision), over the Priority linked server. The columns and why they are new are in
    database/schema/dbo.MeasurementDevices.DecimalPlaces.sql.

    HOW A KYULAN RECORD FINDS ITS DEVICE. Matching on MabaID alone reaches 829 of the 2,715 active
    STAGE devices (2026-12-06, priority-test copy of kyulan). Two more rules, both already true
    elsewhere in this database, take it to 1,422:
      1. Range   - the record's number is a live range's LegacyMabaID (MBA-1019: 21-420-1 and
                   21-420-2 became device 21-420 with two ranges). The values go on THAT range,
                   because kyulan keeps precision per record and the two differ (1/2 vs 1/3).
                   571 devices.
                   2026-12-24 (MBA-1019, PR #167 review): or the range has no LegacyMabaID and the
                   number is its device's own. A meter's probe merged under its first record
                   (21-544-1 took 21-544-2) keeps that number, so its degC range has no old number.
      2. Device  - the device dbo.fnDeviceForMabaId answers for the number, when it has no ranges
                   of its own (a number that is a range's old number was taken by rule 1).
      3. Slash   - kyulan writes 21-712-5 where this database has 21-712/5. Only when no device or
                   range already answers to the exact number. 23 devices.
    Most of the remaining ~1,290 devices have no class and no source (0199, virtual-3525) and are
    not kyulan instruments at all; ~215 more are newer than the kyulan copy STAGE reads.

    A merged device's own row then takes its default from the Temperature range, else its only
    range - the derivation dbo.MeasurementDeviceRanges documents for WorkRangeMin/Max - and its
    highest from the highest of all its ranges. The logger dialog offers one resolution per sensor
    and dbo.AssignMeasurmentDevicesToCalibrator checks it against the device row, so 21-420
    (degC 1/2, RH 1/3) must allow 3 for its RH channel.

    Needs MBA-1019's dbo.MeasurementDeviceRanges and dbo.fnDeviceForMabaId: deploy after them
    (PROD had neither on 2026-12-06).

    WHAT IT WRITES. kyulan is the source of these two values, so a value that differs is
    overwritten (the calibrator's per-calibration choice is made in the logger definition, not
    stored here). A NULL in kyulan never erases a value here. A record whose values are outside
    0..9, or whose default exceeds its highest, is reported and skipped (one record says 18/18).
    Duplicate kyulan numbers: the active record wins, then the newest - even when the winner has
    no precision (then nothing is written for the number; a removed record's values never stand
    in for it).

    Idempotent: a second run reports zero changes.

    @SourceJson is for tests only: a JSON array of {MabaID, DefaultPrecision, HighestPrecision,
    Removed, Added} used instead of kyulan, so the matching can be proven without the linked
    server (database/tests/Test-ImportInstrumentPrecision.sql).

    Run with @Apply = 0 first: it reports what would change and touches nothing.

    Result sets:
      1. summary counters
      2. with @Apply = 0, the changes it would make (capped at 200)
*/
CREATE OR ALTER PROCEDURE dbo.ImportInstrumentPrecisionFromKyulan
    @Apply      BIT = 0,
    @SourceJson NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    CREATE TABLE #K
    (
        MabaID           NVARCHAR(100) COLLATE DATABASE_DEFAULT,
        DefaultPrecision INT,
        HighestPrecision INT,
        Removed          DATETIME,
        Added            DATETIME
    );

    IF @SourceJson IS NOT NULL
        INSERT INTO #K (MabaID, DefaultPrecision, HighestPrecision, Removed, Added)
        SELECT MabaID, DefaultPrecision, HighestPrecision, Removed, Added
        FROM OPENJSON(@SourceJson)
        WITH (MabaID NVARCHAR(100), DefaultPrecision INT, HighestPrecision INT,
              Removed DATETIME, Added DATETIME);
    ELSE
    BEGIN
        /* OPENQUERY so the scan runs on the remote server rather than dragging tblInstr across. */
        DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
        EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'
            SELECT MabaID, DefaultPrecision, HighestPrecision, Removed, Added
            FROM kyulan.dbo.tblInstr
            WHERE MabaID IS NOT NULL';
        SET @Sql = N'SELECT LTRIM(RTRIM(MabaID)), DefaultPrecision, HighestPrecision, Removed, Added FROM ' + @Oq;
        INSERT INTO #K (MabaID, DefaultPrecision, HighestPrecision, Removed, Added)
        EXEC sys.sp_executesql @Sql;
    END;

    /* One record per number: the active one, then the newest. Ranked BEFORE dropping records
       without precision, so a removed record never stands in for an active one that has none. */
    ;WITH Ranked AS
    (
        SELECT *, rn = ROW_NUMBER() OVER (PARTITION BY MabaID
                                          ORDER BY IIF(Removed IS NULL, 0, 1), Added DESC)
        FROM #K
        WHERE MabaID IS NOT NULL
    )
    SELECT MabaID, DefaultPrecision, HighestPrecision,
           IsValid = CAST(IIF(    (DefaultPrecision IS NULL OR DefaultPrecision BETWEEN 0 AND 9)
                              AND (HighestPrecision IS NULL OR HighestPrecision BETWEEN 0 AND 9)
                              AND (DefaultPrecision IS NULL OR HighestPrecision IS NULL
                                   OR DefaultPrecision <= HighestPrecision), 1, 0) AS BIT)
    INTO #Src
    FROM Ranked
    WHERE rn = 1 AND (DefaultPrecision IS NOT NULL OR HighestPrecision IS NOT NULL);

    /* Every (target, kyulan record) pair a rule finds; Pri orders the rules. */
    CREATE TABLE #Match
    (
        TargetKind  VARCHAR(6)    NOT NULL,   -- 'Range' | 'Device'
        TargetId    INT           NOT NULL,   -- MeasurementDeviceRangeId | MeasurementDevices.ID
        DeviceId    INT           NOT NULL,
        MabaID      NVARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
        MatchRule   VARCHAR(6)    NOT NULL,   -- 'Range' | 'Exact' | 'Slash'
        Pri         TINYINT       NOT NULL,
        DefaultDP   TINYINT       NULL,
        HighestDP   TINYINT       NULL
    );

    INSERT INTO #Match
    SELECT 'Range', r.MeasurementDeviceRangeId, r.MeasurementDevicesId, s.MabaID, 'Range', 1,
           s.DefaultPrecision, s.HighestPrecision
    FROM #Src AS s
    JOIN dbo.MeasurementDeviceRanges AS r ON r.IsDeleted = 0
    JOIN dbo.MeasurementDevices AS md ON md.ID = r.MeasurementDevicesId AND md.IsDeleted = 0
    WHERE s.IsValid = 1
      AND (r.LegacyMabaID = s.MabaID
           /* MBA-1019: the range of a device that kept its own number (see the header) */
           OR (r.LegacyMabaID IS NULL AND md.MabaID = s.MabaID));

    /* A device with live ranges takes its values from them (below), never directly. */
    INSERT INTO #Match
    SELECT 'Device', md.ID, md.ID, s.MabaID, 'Exact', 2, s.DefaultPrecision, s.HighestPrecision
    FROM #Src AS s
    CROSS APPLY dbo.fnDeviceForMabaId(s.MabaID) AS f
    JOIN dbo.MeasurementDevices AS md ON md.ID = f.MeasurementDevicesId
    WHERE s.IsValid = 1
      AND NOT EXISTS (SELECT 1 FROM #Match AS m WHERE m.MabaID = s.MabaID)
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                      WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0);

    INSERT INTO #Match
    SELECT 'Device', md.ID, md.ID, s.MabaID, 'Slash', 3, s.DefaultPrecision, s.HighestPrecision
    FROM #Src AS s
    JOIN dbo.MeasurementDevices AS md
         ON md.MabaID LIKE N'%/%' AND REPLACE(md.MabaID, N'/', N'-') = s.MabaID AND md.IsDeleted = 0
    WHERE s.IsValid = 1
      AND NOT EXISTS (SELECT 1 FROM #Match AS m WHERE m.MabaID = s.MabaID)
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevices AS x WHERE x.MabaID = s.MabaID AND x.IsDeleted = 0)
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                      WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0);

    /* One record per target: the strongest rule wins. */
    ;WITH Best AS
    (
        SELECT *, rn = ROW_NUMBER() OVER (PARTITION BY TargetKind, TargetId ORDER BY Pri, MabaID)
        FROM #Match
    )
    SELECT TargetKind, TargetId, DeviceId, MabaID, MatchRule, DefaultDP, HighestDP
    INTO #Target
    FROM Best WHERE rn = 1;

    /* The range changes, as the values the ranges will hold afterwards. */
    SELECT t.TargetId, t.DeviceId, t.MabaID, t.MatchRule,
           OldDefault = r.DefaultDecimalPlaces, OldHighest = r.HighestDecimalPlaces,
           NewDefault = COALESCE(t.DefaultDP, r.DefaultDecimalPlaces),
           NewHighest = COALESCE(t.HighestDP, r.HighestDecimalPlaces)
    INTO #RangeChange
    FROM #Target AS t
    JOIN dbo.MeasurementDeviceRanges AS r ON r.MeasurementDeviceRangeId = t.TargetId
    WHERE t.TargetKind = 'Range';

    DELETE FROM #RangeChange
    WHERE EXISTS (SELECT NewDefault, NewHighest INTERSECT SELECT OldDefault, OldHighest);

    /* A merged device's row (after the change): the default of the Temperature range, else of its
       only range; the highest of all its ranges, so every range's own limit can be chosen. */
    DECLARE @DegC INT = (SELECT TOP (1) ID FROM dbo.Measurements
                         WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);

    ;WITH RangeAfter AS
    (
        SELECT r.MeasurementDeviceRangeId, r.MeasurementDevicesId, r.MeasurementId,
               DefaultDP = COALESCE(c.NewDefault, r.DefaultDecimalPlaces),
               HighestDP = COALESCE(c.NewHighest, r.HighestDecimalPlaces),
               RangeCount = COUNT(*) OVER (PARTITION BY r.MeasurementDevicesId),
               TopHighestDP = MAX(COALESCE(c.NewHighest, r.HighestDecimalPlaces))
                              OVER (PARTITION BY r.MeasurementDevicesId),
               rn = ROW_NUMBER() OVER (PARTITION BY r.MeasurementDevicesId
                                       ORDER BY IIF(r.MeasurementId = @DegC, 0, 1), r.MeasurementDeviceRangeId)
        FROM dbo.MeasurementDeviceRanges AS r
        JOIN dbo.MeasurementDevices AS md ON md.ID = r.MeasurementDevicesId AND md.IsDeleted = 0
        LEFT JOIN #RangeChange AS c ON c.TargetId = r.MeasurementDeviceRangeId
        WHERE r.IsDeleted = 0
    )
    SELECT ra.MeasurementDevicesId AS DeviceId, ra.DefaultDP, HighestDP = ra.TopHighestDP
    INTO #MergedDevice
    FROM RangeAfter AS ra
    WHERE ra.rn = 1
      AND (ra.RangeCount = 1 OR ra.MeasurementId = @DegC)
      AND (ra.DefaultDP IS NOT NULL OR ra.TopHighestDP IS NOT NULL);

    /* The device-row changes: matched directly, or derived from a merged device's ranges. */
    SELECT md.ID AS DeviceId, md.MabaID AS DeviceMabaID, x.SourceMabaID, x.MatchRule,
           OldDefault = md.DefaultDecimalPlaces, OldHighest = md.HighestDecimalPlaces,
           NewDefault = COALESCE(x.DefaultDP, md.DefaultDecimalPlaces),
           NewHighest = COALESCE(x.HighestDP, md.HighestDecimalPlaces)
    INTO #DeviceChange
    FROM (
        SELECT DeviceId, SourceMabaID = MabaID, MatchRule, DefaultDP, HighestDP
        FROM #Target WHERE TargetKind = 'Device'
        UNION ALL
        SELECT DeviceId, NULL, 'Ranges', DefaultDP, HighestDP FROM #MergedDevice
    ) AS x
    JOIN dbo.MeasurementDevices AS md ON md.ID = x.DeviceId;

    DELETE FROM #DeviceChange
    WHERE EXISTS (SELECT NewDefault, NewHighest INTERSECT SELECT OldDefault, OldHighest);

    /* A default above the highest after a partial update (only one side came from kyulan) would
       break the CHECK; such a target is reported, not written. */
    SELECT Kind = 'Range', Id = TargetId INTO #Conflict FROM #RangeChange
    WHERE NewDefault > NewHighest
    UNION ALL
    SELECT 'Device', DeviceId FROM #DeviceChange WHERE NewDefault > NewHighest;

    DELETE c FROM #RangeChange AS c WHERE EXISTS (SELECT 1 FROM #Conflict WHERE Kind = 'Range' AND Id = c.TargetId);
    DELETE c FROM #DeviceChange AS c WHERE EXISTS (SELECT 1 FROM #Conflict WHERE Kind = 'Device' AND Id = c.DeviceId);

    IF @Apply = 1
    BEGIN
        BEGIN TRY
            BEGIN TRANSACTION;

            UPDATE r
            SET r.DefaultDecimalPlaces = c.NewDefault,
                r.HighestDecimalPlaces = c.NewHighest,
                r.UpdateDate           = SYSUTCDATETIME()
            FROM dbo.MeasurementDeviceRanges AS r
            JOIN #RangeChange AS c ON c.TargetId = r.MeasurementDeviceRangeId;

            UPDATE md
            SET md.DefaultDecimalPlaces = c.NewDefault,
                md.HighestDecimalPlaces = c.NewHighest,
                md.UpdateDate           = SYSUTCDATETIME()
            FROM dbo.MeasurementDevices AS md
            JOIN #DeviceChange AS c ON c.DeviceId = md.ID;

            COMMIT TRANSACTION;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            THROW;
        END CATCH
    END;

    SELECT
        Mode                 = CASE WHEN @Apply = 1 THEN 'applied' ELSE 'preview only' END,
        KyulanWithPrecision  = (SELECT COUNT(*) FROM #Src),
        KyulanInvalid        = (SELECT COUNT(*) FROM #Src WHERE IsValid = 0),
        KyulanMatched        = (SELECT COUNT(DISTINCT MabaID) FROM #Target),
        MatchedByRange       = (SELECT COUNT(*) FROM #Target WHERE MatchRule = 'Range'),
        MatchedByExact       = (SELECT COUNT(*) FROM #Target WHERE MatchRule = 'Exact'),
        MatchedBySlash       = (SELECT COUNT(*) FROM #Target WHERE MatchRule = 'Slash'),
        RangesChanged        = (SELECT COUNT(*) FROM #RangeChange),
        DevicesChanged       = (SELECT COUNT(*) FROM #DeviceChange),
        SkippedConflicts     = (SELECT COUNT(*) FROM #Conflict);

    IF @Apply = 0
        SELECT TOP (200) *
        FROM (
            SELECT Kind = 'Range', Id = TargetId, DeviceId, KyulanMabaID = MabaID, MatchRule,
                   OldDefault, OldHighest, NewDefault, NewHighest
            FROM #RangeChange
            UNION ALL
            SELECT 'Device', DeviceId, DeviceId, SourceMabaID, MatchRule,
                   OldDefault, OldHighest, NewDefault, NewHighest
            FROM #DeviceChange
        ) AS x
        ORDER BY DeviceId, Kind DESC;
END
GO
