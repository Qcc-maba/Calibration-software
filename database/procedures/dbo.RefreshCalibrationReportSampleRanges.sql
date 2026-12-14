SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.RefreshCalibrationReportSampleRanges                                      MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Works out which samples a device's report used, for dbo.LinkCalibrationReportSamples (at Send) and
    dbo.SaveCalibrationSamples (when late samples arrive for a device already sent). Returns no result
    set: it fills the caller's #Linked (LoggerKey NVARCHAR(64), FromUtc DATETIME2(3), ToUtc DATETIME2(3)),
    which the caller creates and empties. Design: Jira MBA-1012 38930.

    Worked out here, not sent by the page: a cycle point names its sensor by device id only, while the
    loggers and channels a sensor was on are in the samples. So:
      - the windows: the device's live cycles, start to end, in station local time as cycles are kept;
      - the sensors: the devices on the device's live measurement points, by their MABA number and by
        the old numbers of a merged device (MBA-1019: a station may still name 30-1000-1);
      - for each logger whose samples carry one of those sensors inside a window, one range: the window
        itself in UTC. The window, not the scans already here, so scans copied later are covered.
        Cycles are kept in the stations' time, Israel's, whatever zone the SQL Server runs in (review of
        #131): the window is converted by dbo.fnStationWindowUtc.

    @Apply  0: only fills #Linked. 1: also replaces the device's rows in dbo.CalibrationReportSampleRanges
            and stamps LinkedUtc on its dbo.CalibrationReportSampleLinks row.
*/
CREATE OR ALTER PROCEDURE dbo.RefreshCalibrationReportSampleRanges
    @OrderDetailsItemId INT,
    @MbaReportNumber    NVARCHAR(50) = NULL,
    @UserId             INT = NULL,
    @Apply              BIT = 0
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

    DROP TABLE IF EXISTS #Windows;
    SELECT w.FromUtc, w.ToUtc
    INTO #Windows
    FROM dbo.CalibrationCycles AS c
    CROSS APPLY dbo.fnStationWindowUtc(CAST(c.CalibrationCycleStartDate AS DATETIME2(3)),
                                       CAST(c.CalibrationCycleEndDate AS DATETIME2(3))) AS w
    WHERE c.OrderDetailsItemId = @OrderDetailsItemId AND c.IsDeleted = 0
      AND c.CalibrationCycleEndDate >= c.CalibrationCycleStartDate;

    DROP TABLE IF EXISTS #SensorNumbers;
    SELECT DISTINCT MabaID = n.MabaID COLLATE DATABASE_DEFAULT
    INTO #SensorNumbers
    FROM (SELECT DISTINCT p.SensorMeasurementDeviceId
          FROM dbo.MeasurmentPointsToCalibrationCycles AS p
          WHERE p.OrderDetailsItemId = @OrderDetailsItemId AND p.IsDeleted = 0) AS s
    CROSS APPLY (SELECT md.MabaID FROM dbo.MeasurementDevices AS md WHERE md.ID = s.SensorMeasurementDeviceId
                 UNION
                 SELECT r.LegacyMabaID FROM dbo.MeasurementDeviceRanges AS r
                 WHERE r.MeasurementDevicesId = s.SensorMeasurementDeviceId AND r.LegacyMabaID IS NOT NULL) AS n
    WHERE NULLIF(LTRIM(RTRIM(n.MabaID)), N'') IS NOT NULL;

    /* matched in UTC: the window converted (both passes of the repeated hour at its edges), the scans by their instant */
    INSERT INTO #Linked (LoggerKey, FromUtc, ToUtc)
    SELECT DISTINCT x.LoggerKey, w.FromUtc, w.ToUtc
    FROM #Windows AS w
    JOIN dbo.CalibrationSamples AS x
      ON x.ScanTimeUtc BETWEEN w.FromUtc AND w.ToUtc
    WHERE x.SensorMabaId IN (SELECT MabaID FROM #SensorNumbers);

    IF @Apply = 1
    BEGIN
        DELETE FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @OrderDetailsItemId;
        INSERT INTO dbo.CalibrationReportSampleRanges (OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, MbaReportNumber, CreatedBy)
        SELECT @OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, NULLIF(LTRIM(RTRIM(@MbaReportNumber)), N''), @UserId
        FROM #Linked;
        UPDATE dbo.CalibrationReportSampleLinks SET LinkedUtc = SYSUTCDATETIME(), NeedsRelink = 0
        WHERE OrderDetailsItemId = @OrderDetailsItemId;
    END
    COMMIT TRANSACTION;
END
GO
