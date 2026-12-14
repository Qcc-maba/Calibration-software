SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationReportSampleRanges                                         MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Links a device's report to the samples it used (dbo.CalibrationReportSampleRanges): the set sent
    replaces the device's set. Written at Send, after the samples of those ranges were copied by
    dbo.SaveCalibrationSamples. Design: Jira MBA-1012 38930.

    @OrderDetailsItemId  the device.
    @MbaReportNumber     its report number, as on the item ('2603086\4'); may be null.
    @Ranges              JSON array, one object per logger and range; [] clears the set:
        {"logger": "21-337", "fromUtc": "2026-12-14T06:00:00.000Z", "toUtc": "2026-12-14T09:30:00.000Z"}
        Ranges of one logger must not overlap (touching is fine).

    Answer: one row per range (in logger and time order) - LoggerKey, FromUtc, ToUtc, Outcome
    (WouldSave | Saved), and the scans and channel rows dbo.CalibrationSamples holds in it, so the page
    can tell the calibrator if what the station recorded is not all on the server (criterion 10).

    Refused with THROW 51000: an unknown user, no device, malformed JSON, a missing logger, a time
    that is not UTC (…Z), a range that ends before it starts, overlapping ranges of one logger.

    @Apply  0 (default) writes nothing; 1 replaces the set.
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationReportSampleRanges
    @LoggedInUserEmail  NVARCHAR(255),
    @OrderDetailsItemId INT,
    @MbaReportNumber    NVARCHAR(50) = NULL,
    @Ranges             NVARCHAR(MAX),
    @Apply              BIT = 0
/*
EXEC dbo.SaveCalibrationReportSampleRanges @LoggedInUserEmail = N'ezequiel_lo@mba.co.il',
    @OrderDetailsItemId = 3077, @MbaReportNumber = N'2603086\4', @Apply = 0,
    @Ranges = N'[{"logger":"21-337","fromUtc":"2026-12-14T06:00:00.000Z","toUtc":"2026-12-14T09:30:00.000Z"}]'
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @OrderDetailsItemId IS NULL
        THROW 51000, 'OrderDetailsItemId is needed.', 1;
    IF @Ranges IS NULL OR ISJSON(@Ranges) = 0 OR LEFT(LTRIM(REPLACE(REPLACE(REPLACE(@Ranges, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')), 1) <> N'['
        THROW 51000, 'Ranges must be a JSON array.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Ranges) AS e WHERE e.[type] <> 5)
        THROW 51000, 'Every range must be a JSON object.', 1;

    DROP TABLE IF EXISTS #Sent;
    SELECT LoggerKey = NULLIF(LTRIM(RTRIM(j.LoggerText)), N'') COLLATE DATABASE_DEFAULT, j.FromText, j.ToText
    INTO #Sent
    FROM OPENJSON(@Ranges) AS e
    CROSS APPLY OPENJSON(e.[value])
         WITH (LoggerText NVARCHAR(100) N'$.logger',
               FromText   NVARCHAR(100) N'$.fromUtc',
               ToText     NVARCHAR(100) N'$.toUtc') AS j;

    IF EXISTS (SELECT 1 FROM #Sent WHERE LoggerKey IS NULL OR LEN(LoggerKey) > 64)
        THROW 51000, 'Every range needs its logger (at most 64 characters).', 1;
    IF EXISTS (SELECT 1 FROM #Sent AS s CROSS APPLY (VALUES (s.FromText), (s.ToText)) AS t(v)
               WHERE t.v IS NULL OR RTRIM(t.v) NOT LIKE N'%Z'
                  OR t.v NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                  OR TRY_CONVERT(DATETIME2(3), LEFT(RTRIM(t.v), LEN(RTRIM(t.v)) - 1), 126) IS NULL)
        THROW 51000, 'fromUtc and toUtc must be yyyy-mm-ddThh:mi:ss.mmmZ.', 1;

    DROP TABLE IF EXISTS #New;
    SELECT LoggerKey,
           FromUtc = TRY_CONVERT(DATETIME2(3), LEFT(RTRIM(FromText), LEN(RTRIM(FromText)) - 1), 126),
           ToUtc   = TRY_CONVERT(DATETIME2(3), LEFT(RTRIM(ToText), LEN(RTRIM(ToText)) - 1), 126)
    INTO #New
    FROM #Sent;

    IF EXISTS (SELECT 1 FROM #New WHERE ToUtc < FromUtc)
        THROW 51000, 'A range ends before it starts.', 1;
    IF EXISTS (SELECT 1 FROM #New AS a JOIN #New AS b
                 ON a.LoggerKey = b.LoggerKey AND a.FromUtc < b.ToUtc AND b.FromUtc < a.ToUtc
                AND NOT (a.FromUtc = b.FromUtc AND a.ToUtc = b.ToUtc)
               UNION ALL
               SELECT 1 FROM #New GROUP BY LoggerKey, FromUtc HAVING COUNT(*) > 1)
        THROW 51000, 'Ranges of one logger must not overlap.', 1;

    IF @Apply = 1
    BEGIN
        BEGIN TRANSACTION;
        DELETE FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @OrderDetailsItemId;
        INSERT INTO dbo.CalibrationReportSampleRanges (OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, MbaReportNumber, CreatedBy)
        SELECT @OrderDetailsItemId, LoggerKey, FromUtc, ToUtc, NULLIF(LTRIM(RTRIM(@MbaReportNumber)), N''), @UserId
        FROM #New;
        COMMIT TRANSACTION;
    END

    SELECT n.LoggerKey, n.FromUtc, n.ToUtc,
           Outcome      = CASE WHEN @Apply = 1 THEN 'Saved' ELSE 'WouldSave' END,
           ScansOnServer = (SELECT COUNT(DISTINCT x.ScanTimeUtc) FROM dbo.CalibrationSamples AS x
                            WHERE x.LoggerKey = n.LoggerKey AND x.ScanTimeUtc BETWEEN n.FromUtc AND n.ToUtc),
           RowsOnServer  = (SELECT COUNT(*) FROM dbo.CalibrationSamples AS x
                            WHERE x.LoggerKey = n.LoggerKey AND x.ScanTimeUtc BETWEEN n.FromUtc AND n.ToUtc)
    FROM #New AS n
    ORDER BY n.LoggerKey, n.FromUtc;
END
GO
