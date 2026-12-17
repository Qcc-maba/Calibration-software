SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.LinkCalibrationReportSamples                                              MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Links a device's report to the samples it used (criterion 14), called at Send. Design: Jira
    MBA-1012 38930.

    @Apply = 1:
      - records the request in dbo.CalibrationReportSampleLinks (the report number replaced when sent again);
      - replaces the device's ranges in dbo.CalibrationReportSampleRanges, worked out by
        dbo.RefreshCalibrationReportSampleRanges: the loggers whose samples carry one of the device's
        sensors inside its cycles, each over the cycle's marker windows in UTC (MBA-1107; the cycle's own
        span when it has no marker with a range).
    The Send freezes the windows and sensors it used (review of #131, decided by Ezequiel). A station that
    copies its samples after the Send (offline, slow) is still linked: when dbo.SaveCalibrationSamples stores
    scans inside those windows, it adds their loggers' ranges, never removing any. So no rows now means "none
    copied yet", not "none". The request stays NeedsRelink until its refresh succeeds.

    @Apply  0 (default) writes nothing and answers what would be linked.

    Answer: one row per range (logger and time order) - LoggerKey, FromUtc, ToUtc, Outcome
    (WouldSave | Saved), ScansOnServer and RowsOnServer (every channel of that logger in the range).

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
    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @OrderDetailsItemId IS NULL
        THROW 51000, 'OrderDetailsItemId is needed.', 1;
    DECLARE @Report NVARCHAR(50) = NULLIF(LTRIM(RTRIM(@MbaReportNumber)), N'');

    IF @Apply = 1
    BEGIN
        MERGE dbo.CalibrationReportSampleLinks WITH (HOLDLOCK) AS t
        USING (SELECT OrderDetailsItemId = @OrderDetailsItemId) AS s ON t.OrderDetailsItemId = s.OrderDetailsItemId
        /* NeedsRelink until the refresh below succeeds (review of #131): if it fails, the next upload tries it again */
        /* a Send again freezes afresh (review of #131): until its refresh succeeds nothing is frozen, so a retry is
           done as this Send would be, never against the previous Send's windows */
        WHEN MATCHED THEN UPDATE SET MbaReportNumber = @Report, RequestedUtc = SYSUTCDATETIME(), RequestedBy = @UserId,
                                     NeedsRelink = 1, RelinkAttempts = 0, LastRelinkAttemptUtc = NULL,
                                     Windows = NULL, Sensors = NULL, WindowsFromUtc = NULL, WindowsToUtc = NULL
        WHEN NOT MATCHED THEN INSERT (OrderDetailsItemId, MbaReportNumber, RequestedBy, NeedsRelink)
                              VALUES (@OrderDetailsItemId, @Report, @UserId, 1);
    END

    DROP TABLE IF EXISTS #Linked;
    CREATE TABLE #Linked (LoggerKey NVARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, FromUtc DATETIME2(3) NOT NULL, ToUtc DATETIME2(3) NOT NULL);
    EXEC dbo.RefreshCalibrationReportSampleRanges @OrderDetailsItemId = @OrderDetailsItemId,
         @MbaReportNumber = @Report, @UserId = @UserId, @Apply = @Apply, @Replace = 1;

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
