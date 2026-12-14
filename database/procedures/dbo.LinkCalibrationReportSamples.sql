SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.LinkCalibrationReportSamples                                              MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Links a device's report to the samples it used (criterion 14), called at Send once the station has
    copied its samples (dbo.SaveCalibrationSamples). The set it finds replaces the device's set in
    dbo.CalibrationReportSampleRanges. Design: Jira MBA-1012 38930.

    Worked out here, not sent by the page: a cycle point names its sensor by device id only, while the
    loggers and channels a sensor was on are in the samples. So:
      - the windows: the device's live cycles, start to end, in station local time as cycles are kept;
      - the sensors: the devices on the device's live measurement points, by their MABA number and by
        the old numbers of a merged device (MBA-1019: a station may still name 30-1000-1);
      - for each logger whose samples carry one of those sensors inside a window, one range: the window
        itself, converted to UTC with the server's zone (CURRENT_TIMEZONE_ID(); STAGE and PROD run on
        Israel time, as the stations). The window, not the scans already here: a Send made before the
        station copied everything is still linked to the scans that arrive after it.

    @Apply  0 (default) writes nothing; 1 replaces the device's set.

    Answer: one row per range (logger and time order) - LoggerKey, FromUtc, ToUtc, Outcome
    (WouldSave | Saved), ScansOnServer and RowsOnServer (every channel of that logger in the range).
    No rows: no copied sample matches the device yet (the station has not sent them, or the device was
    not calibrated on a station with a journal); with @Apply = 1 the device's set is then cleared.

    Refused with THROW 51000: an unknown user, no device.
*/
CREATE OR ALTER PROCEDURE dbo.LinkCalibrationReportSamples
    @LoggedInUserEmail  NVARCHAR(255),
    @OrderDetailsItemId INT,
    @MbaReportNumber    NVARCHAR(50) = NULL,
    @Apply              BIT = 0
/*
EXEC dbo.LinkCalibrationReportSamples @LoggedInUserEmail = N'ezequiel_lo@mba.co.il',
     @OrderDetailsItemId = 3077, @MbaReportNumber = N'2603086\4', @Apply = 0
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    DECLARE @ServerZone SYSNAME = CURRENT_TIMEZONE_ID();
    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @OrderDetailsItemId IS NULL
        THROW 51000, 'OrderDetailsItemId is needed.', 1;

    DROP TABLE IF EXISTS #Windows;
    SELECT WindowStart = CAST(c.CalibrationCycleStartDate AS DATETIME2(3)),
           WindowEnd   = CAST(c.CalibrationCycleEndDate AS DATETIME2(3))
    INTO #Windows
    FROM dbo.CalibrationCycles AS c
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

    DROP TABLE IF EXISTS #Ranges;
    SELECT DISTINCT x.LoggerKey, w.WindowStart, w.WindowEnd
    INTO #Ranges
    FROM #Windows AS w
    JOIN dbo.CalibrationSamples AS x
      ON x.ScanTimeLocal BETWEEN w.WindowStart AND w.WindowEnd
    WHERE x.SensorMabaId IN (SELECT MabaID FROM #SensorNumbers);

    /* the window in UTC; two cycles never share a start (their key), so one row per logger and start */
    DROP TABLE IF EXISTS #Linked;
    SELECT LoggerKey,
           FromUtc = CAST(MIN(WindowStart) AT TIME ZONE @ServerZone AT TIME ZONE 'UTC' AS DATETIME2(3)),
           ToUtc   = CAST(MAX(WindowEnd) AT TIME ZONE @ServerZone AT TIME ZONE 'UTC' AS DATETIME2(3))
    INTO #Linked
    FROM #Ranges
    GROUP BY LoggerKey, WindowStart;

    IF @Apply = 1
    BEGIN
        BEGIN TRANSACTION;
        DELETE FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @OrderDetailsItemId;
        INSERT INTO dbo.CalibrationReportSampleRanges (OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, MbaReportNumber, CreatedBy)
        SELECT @OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, NULLIF(LTRIM(RTRIM(@MbaReportNumber)), N''), @UserId
        FROM #Linked;
        COMMIT TRANSACTION;
    END

    SELECT l.LoggerKey, l.FromUtc, l.ToUtc,
           Outcome       = CASE WHEN @Apply = 1 THEN 'Saved' ELSE 'WouldSave' END,
           ScansOnServer = (SELECT COUNT(DISTINCT x.ScanTimeUtc) FROM dbo.CalibrationSamples AS x
                            WHERE x.LoggerKey = l.LoggerKey AND x.ScanTimeUtc BETWEEN l.FromUtc AND l.ToUtc),
           RowsOnServer  = (SELECT COUNT(*) FROM dbo.CalibrationSamples AS x
                            WHERE x.LoggerKey = l.LoggerKey AND x.ScanTimeUtc BETWEEN l.FromUtc AND l.ToUtc)
    FROM #Linked AS l
    ORDER BY l.LoggerKey, l.FromUtc;
END
GO
