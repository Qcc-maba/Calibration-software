SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.RefreshCalibrationReportSampleRanges                                      MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Works out which samples a device's report used, for dbo.LinkCalibrationReportSamples (at Send) and
    dbo.SaveCalibrationSamples (when late samples arrive for a device already sent). Returns no result
    set: it fills the caller's #Linked (LoggerKey NVARCHAR(64), FromUtc DATETIME2(3), ToUtc DATETIME2(3)),
    which the caller creates and empties. Design: Jira MBA-1012 38930; decisions of the reviews on the ticket.

    Worked out here, not sent by the page: a cycle point names its sensor by device id only, while the
    loggers and channels a sensor was on are in the samples.
      - the windows: at Send (@Replace = 1), the device's live cycles, whose start, end and marker times
        are stored in UTC since MBA-1020 (they were Israel time, converted by dbo.fnStationWindowUtc,
        which nothing calls any more); afterwards, the
        windows that Send stored in dbo.CalibrationReportSampleLinks.Windows. MBA-1107 (decided by Ezequiel,
        Jira 39060): a cycle with live markers is linked over its markers, one window per marker with a range,
        from its first line to its last (Time1 to Time3, else Time2) - since MBA-1065 the cycle's result comes
        from its Calibration pair and the report prints every marker's results, while the cycle row keeps its
        default span. A one-line General marker has no range and adds no window. A cycle with no live marker
        that has a range keeps its own start-end span;
      - the sensors: at Send, the devices on the device's live measurement points, by their MABA number and
        by the old numbers of a merged device (MBA-1019); afterwards, the ones the Send stored (Sensors);
      - for each logger whose samples carry one of those sensors inside a window, one range: the window
        itself, so scans copied later are covered. One row per logger and window start.

    The link is frozen at Send (review of #131, decided by Ezequiel): a relink (@Replace = 0) only adds the
    ranges of scans that arrived late in the Send's windows and never removes any, so a cycle edited or
    deleted after the Send does not change what the sent report is linked to. A Send again replaces all.

    @Apply    0: only fills #Linked. 1: also writes dbo.CalibrationReportSampleRanges (replace or add) and,
              on success, stamps LinkedUtc and clears NeedsRelink / RelinkAttempts.
    @Replace  1 at Send (the live cycles, the set replaced and frozen), 0 for a relink (the frozen windows).
*/
CREATE OR ALTER PROCEDURE dbo.RefreshCalibrationReportSampleRanges
    @OrderDetailsItemId INT,
    @MbaReportNumber    NVARCHAR(50) = NULL,
    @UserId             INT = NULL,
    @Apply              BIT = 0,
    @Replace            BIT = 1
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF OBJECT_ID('tempdb..#Linked') IS NULL
        THROW 51000, 'The caller creates #Linked (LoggerKey, FromUtc, ToUtc).', 1;

    /* Review of #131: one refresh of a device at a time, computed and applied in one transaction, so two that
       overlap (two chunks, or a chunk and a Send) cannot leave the older picture in place. */
    BEGIN TRANSACTION;
    IF @Apply = 1
    BEGIN
        DECLARE @Resource NVARCHAR(255) = N'MBA-1012.ReportSamples.' + CONVERT(NVARCHAR(20), @OrderDetailsItemId);
        DECLARE @Locked INT;
        EXEC @Locked = sys.sp_getapplock @Resource = @Resource, @LockMode = 'Exclusive', @LockOwner = 'Transaction',
                                         @LockTimeout = 30000;
        /* XACT_ABORT is on: the THROW ends the transaction (a caller's too, which gets the error) */
        IF @Locked < 0
            THROW 51000, 'Another link of this device is still running; try again.', 1;
    END

    /* the request this refresh works for (review of #131): a re-Send committed meanwhile replaces it, and then
       this refresh must neither clear its NeedsRelink nor freeze over it */
    DECLARE @RequestedUtc DATETIME2(3), @RowFrozen BIT, @RowReport NVARCHAR(50), @RowExists BIT = 0;
    SELECT @RequestedUtc = RequestedUtc, @RowFrozen = CASE WHEN Windows IS NULL THEN 0 ELSE 1 END,
           @RowReport = MbaReportNumber, @RowExists = 1
    FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @OrderDetailsItemId;

    /* review of #131 (round 8): a relink's @Replace = 0 was decided before this lock. If a re-Send committed in
       between, nothing is frozen any more, and relinking against no windows would clear the re-Send's NeedsRelink
       with nothing linked. Do it as the Send would, for the report now on the row. */
    IF @Apply = 1 AND @Replace = 0 AND @RowExists = 1 AND @RowFrozen = 0
        SELECT @Replace = 1, @MbaReportNumber = @RowReport;

    DROP TABLE IF EXISTS #Windows;
    CREATE TABLE #Windows (FromUtc DATETIME2(3) NOT NULL, ToUtc DATETIME2(3) NOT NULL);
    DROP TABLE IF EXISTS #SensorNumbers;
    CREATE TABLE #SensorNumbers (MabaID NVARCHAR(50) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY);

    IF @Replace = 1
    BEGIN
        /* MBA-1107: a cycle's live markers with a range, else the cycle's own span */
        INSERT INTO #Windows (FromUtc, ToUtc)
        SELECT DISTINCT w.FromUtc, w.ToUtc
        FROM dbo.CalibrationCycles AS c
        JOIN dbo.CalibrationCycleMarkers AS m
          ON m.OrderDetailsItemId = c.OrderDetailsItemId
         AND m.CalibrationCycleStartDate = c.CalibrationCycleStartDate
         AND m.IsDeleted = 0
        CROSS APPLY (SELECT FromUtc = CAST(m.Time1 AS DATETIME2(3)),
                            ToUtc   = CAST(COALESCE(m.Time3, m.Time2) AS DATETIME2(3))) AS w  /* MBA-1020: stored in UTC */
        WHERE c.OrderDetailsItemId = @OrderDetailsItemId AND c.IsDeleted = 0
          AND COALESCE(m.Time3, m.Time2) IS NOT NULL
        UNION
        SELECT w.FromUtc, w.ToUtc
        FROM dbo.CalibrationCycles AS c
        CROSS APPLY (SELECT FromUtc = CAST(c.CalibrationCycleStartDate AS DATETIME2(3)),
                            ToUtc   = CAST(c.CalibrationCycleEndDate AS DATETIME2(3))) AS w  /* MBA-1020: stored in UTC */
        WHERE c.OrderDetailsItemId = @OrderDetailsItemId AND c.IsDeleted = 0
          AND c.CalibrationCycleEndDate >= c.CalibrationCycleStartDate
          AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleMarkers AS m
                          WHERE m.OrderDetailsItemId = c.OrderDetailsItemId
                            AND m.CalibrationCycleStartDate = c.CalibrationCycleStartDate
                            AND m.IsDeleted = 0
                            AND COALESCE(m.Time3, m.Time2) IS NOT NULL);

        INSERT INTO #SensorNumbers (MabaID)
        SELECT DISTINCT LTRIM(RTRIM(n.MabaID))
        FROM (SELECT DISTINCT p.SensorMeasurementDeviceId
              FROM dbo.MeasurmentPointsToCalibrationCycles AS p
              WHERE p.OrderDetailsItemId = @OrderDetailsItemId AND p.IsDeleted = 0) AS s
        CROSS APPLY (SELECT md.MabaID FROM dbo.MeasurementDevices AS md WHERE md.ID = s.SensorMeasurementDeviceId
                     UNION
                     SELECT r.LegacyMabaID FROM dbo.MeasurementDeviceRanges AS r
                     WHERE r.MeasurementDevicesId = s.SensorMeasurementDeviceId AND r.LegacyMabaID IS NOT NULL) AS n
        WHERE NULLIF(LTRIM(RTRIM(n.MabaID)), N'') IS NOT NULL;
    END
    ELSE
    BEGIN
        DECLARE @FrozenWindows NVARCHAR(MAX), @FrozenSensors NVARCHAR(MAX);
        SELECT @FrozenWindows = Windows, @FrozenSensors = Sensors
        FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @OrderDetailsItemId;

        IF ISJSON(@FrozenWindows) = 1
            INSERT INTO #Windows (FromUtc, ToUtc)
            SELECT DISTINCT w.FromUtc, w.ToUtc
            FROM OPENJSON(@FrozenWindows) WITH (FromUtc DATETIME2(3) N'$.fromUtc', ToUtc DATETIME2(3) N'$.toUtc') AS w
            WHERE w.FromUtc IS NOT NULL AND w.ToUtc IS NOT NULL;
        IF ISJSON(@FrozenSensors) = 1
            INSERT INTO #SensorNumbers (MabaID)
            SELECT DISTINCT LTRIM(RTRIM(j.[value])) FROM OPENJSON(@FrozenSensors) AS j
            WHERE NULLIF(LTRIM(RTRIM(j.[value])), N'') IS NOT NULL;
    END

    /* matched in UTC; one row per logger and window start (review of #131: the ranges' key), the longest end */
    INSERT INTO #Linked (LoggerKey, FromUtc, ToUtc)
    SELECT x.LoggerKey, w.FromUtc, MAX(w.ToUtc)
    FROM #Windows AS w
    JOIN dbo.CalibrationSamples AS x
      ON x.ScanTimeUtc BETWEEN w.FromUtc AND w.ToUtc
    WHERE x.SensorMabaId IN (SELECT MabaID FROM #SensorNumbers)
    GROUP BY x.LoggerKey, w.FromUtc;

    IF @Apply = 1
    BEGIN
        IF @Replace = 1
        BEGIN
            DELETE FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @OrderDetailsItemId;
            UPDATE dbo.CalibrationReportSampleLinks
            /* an empty freeze is [] (review of #131): NULL means "not frozen yet" */
            SET Windows = ISNULL((SELECT fromUtc = CONVERT(VARCHAR(23), FromUtc, 126), toUtc = CONVERT(VARCHAR(23), ToUtc, 126)
                                  FROM #Windows FOR JSON PATH), N'[]'),
                Sensors = ISNULL((SELECT N'[' + STRING_AGG(N'"' + STRING_ESCAPE(MabaID, 'json') + N'"', N',') + N']' FROM #SensorNumbers), N'[]'),
                WindowsFromUtc = (SELECT MIN(FromUtc) FROM #Windows),
                WindowsToUtc = (SELECT MAX(ToUtc) FROM #Windows)
            WHERE OrderDetailsItemId = @OrderDetailsItemId AND RequestedUtc = @RequestedUtc;
        END
        INSERT INTO dbo.CalibrationReportSampleRanges (OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, MbaReportNumber, CreatedBy)
        SELECT @OrderDetailsItemId, l.LoggerKey, l.FromUtc, l.ToUtc, NULLIF(LTRIM(RTRIM(@MbaReportNumber)), N''), @UserId
        FROM #Linked AS l
        WHERE NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportSampleRanges AS r
                          WHERE r.OrderDetailsItemId = @OrderDetailsItemId AND r.LoggerKey = l.LoggerKey AND r.FromUtc = l.FromUtc);
        UPDATE dbo.CalibrationReportSampleLinks
        SET LinkedUtc = SYSUTCDATETIME(), NeedsRelink = 0, RelinkAttempts = 0, LastRelinkAttemptUtc = NULL
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND RequestedUtc = @RequestedUtc;
    END
    COMMIT TRANSACTION;
END
GO
