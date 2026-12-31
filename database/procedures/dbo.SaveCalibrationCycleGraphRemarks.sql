-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationCycleGraphRemarks                                                  MBA-1148
    ---------------------------------------------------------------------------------------------
    Saves one chamber cycle's graph remarks as a whole, in one transaction: the set sent replaces
    the set saved, as dbo.SaveCalibrationCycleMarkers does for markers. See
    dbo.CalibrationCycleGraphRemarks for what is stored and why.

    @OrderDetailsItemId + @CalibrationCycleStartDate  the cycle (the key of dbo.CalibrationCycles).
            It must exist and be live, so a new cycle is saved first.

    @Remarks  JSON array; [] clears the cycle's remarks. One object per remark:
        {"Time": "2026-12-22T07:58:00.000Z", "Value": 20.1, "Text": "door opened"}
        Time   the moment it points at, in UTC with the Z (MBA-1020); a time with no zone is refused
        Value  the graph value it points at; optional
        Text   the remark, 1 to 1000 characters
        Key names are checked exactly, so a misspelled key is refused rather than read as absent.

    @Apply  0 (default) writes nothing and returns the set as it would be saved; 1 saves.
    Saving the same set again writes nothing (Outcome NoChange).

    One result set: one row per remark - Outcome (WouldSave | Saved | NoChange), RemarkTime,
    RemarkValue, RemarkText. An empty set returns no rows.

    Like the markers, refuses (55001, dbo.ThrowIfReportResultsLocked) a change while the report is
    being updated (MBA-1030); an unchanged re-save passes.
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationCycleGraphRemarks
    @LoggedInUserEmail         NVARCHAR(255),
    @OrderDetailsItemId        INT,
    @CalibrationCycleStartDate DATETIME2(0),
    @Remarks                   NVARCHAR(MAX),
    @Apply                     BIT = 0
/*
EXEC dbo.SaveCalibrationCycleGraphRemarks
    @LoggedInUserEmail = N'ezequiel_lo@mba.co.il', @OrderDetailsItemId = 3077,
    @CalibrationCycleStartDate = '2026-10-20 06:00:00',
    @Remarks = N'[{"Time":"2026-10-20T07:00:00.000Z","Value":20.1,"Text":"door opened"}]',
    @Apply = 0
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);

    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @CalibrationCycleStartDate IS NULL
        THROW 51000, 'CalibrationCycleStartDate is needed.', 1;
    IF @Remarks IS NULL OR ISJSON(@Remarks) = 0 OR LEFT(LTRIM(REPLACE(REPLACE(REPLACE(@Remarks, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')), 1) <> N'['
        THROW 51000, 'Remarks must be a JSON array.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Remarks) AS e WHERE e.[type] <> 5)
        THROW 51000, 'Every remark must be a JSON object.', 1;
    /* JSON paths are case-sensitive: a misspelled key would silently read as absent */
    IF EXISTS (SELECT 1 FROM OPENJSON(@Remarks) AS e
               CROSS APPLY OPENJSON(e.[value]) AS k
               WHERE k.[key] COLLATE Latin1_General_100_BIN2 NOT IN (N'Time', N'Value', N'Text'))
        THROW 51000, 'Unknown key in a remark: only Time, Value and Text are read.', 1;

    DROP TABLE IF EXISTS #Sent;
    SELECT j.*
    INTO #Sent
    FROM OPENJSON(@Remarks) AS e
    CROSS APPLY OPENJSON(e.[value])
         WITH (RemarkTime  NVARCHAR(100)  N'$.Time',
               RemarkValue NVARCHAR(100)  N'$.Value',
               RemarkText  NVARCHAR(4000) N'$.Text') AS j;

    /* MBA-1020: times are UTC and must say so with a Z; the Z is dropped before the conversion */
    IF EXISTS (SELECT 1 FROM #Sent WHERE RemarkTime IS NULL OR RTRIM(RemarkTime) NOT LIKE N'%[Zz]')
        THROW 51000, 'Every remark needs its Time in UTC: yyyy-mm-ddThh:mi:ss.mmmZ (with the Z, no +hh:mm).', 1;
    UPDATE #Sent SET RemarkTime = LEFT(RTRIM(RemarkTime), LEN(RTRIM(RemarkTime)) - 1);
    IF EXISTS (SELECT 1 FROM #Sent
               WHERE RemarkTime NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                  OR TRY_CONVERT(DATETIME2(3), RemarkTime, 126) IS NULL)
        THROW 51000, 'A remark time is not a valid date and time: send yyyy-mm-ddThh:mi:ss.mmmZ.', 1;
    IF EXISTS (SELECT 1 FROM #Sent
               WHERE RemarkValue IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(18,6), RemarkValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, RemarkValue))) IS NULL)
        THROW 51000, 'A remark Value must be a number.', 1;
    IF EXISTS (SELECT 1 FROM #Sent WHERE NULLIF(LTRIM(RTRIM(RemarkText)), N'') IS NULL OR LEN(RemarkText) > 1000)
        THROW 51000, 'Every remark needs a Text of 1 to 1000 characters.', 1;

    DROP TABLE IF EXISTS #New;
    SELECT RemarkTime  = TRY_CONVERT(DATETIME2(3), s.RemarkTime, 126),
           RemarkValue = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.RemarkValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.RemarkValue))),
           RemarkText  = CAST(s.RemarkText AS NVARCHAR(1000)) COLLATE DATABASE_DEFAULT
    INTO #New
    FROM #Sent AS s;

    BEGIN TRANSACTION;

    /* holding the cycle row, so two saves of the same cycle cannot interleave */
    IF NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WITH (UPDLOCK, HOLDLOCK)
                   WHERE OrderDetailsItemId = @OrderDetailsItemId
                     AND CalibrationCycleStartDate = @CalibrationCycleStartDate
                     AND IsDeleted = 0)
        THROW 51000, 'No live calibration cycle starts at that time on this line.', 1;

    DROP TABLE IF EXISTS #Old;
    SELECT r.CalibrationCycleGraphRemarkId, r.RemarkTime, r.RemarkValue, r.RemarkText
    INTO #Old
    FROM dbo.CalibrationCycleGraphRemarks AS r WITH (UPDLOCK, HOLDLOCK)
    WHERE r.OrderDetailsItemId = @OrderDetailsItemId
      AND r.CalibrationCycleStartDate = @CalibrationCycleStartDate
      AND r.IsDeleted = 0;

    /* compared as multisets, in binary for the text (a corrected letter case is a change) */
    DECLARE @NoChange BIT =
        CASE WHEN NOT EXISTS (SELECT RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2, COUNT(*)
                              FROM #New GROUP BY RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2
                              EXCEPT
                              SELECT RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2, COUNT(*)
                              FROM #Old GROUP BY RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2)
              AND NOT EXISTS (SELECT RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2, COUNT(*)
                              FROM #Old GROUP BY RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2
                              EXCEPT
                              SELECT RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2, COUNT(*)
                              FROM #New GROUP BY RemarkTime, RemarkValue, RemarkText COLLATE Latin1_General_100_BIN2)
             THEN 1 ELSE 0 END;

    /* MBA-1030: the results of a report under correction are locked; an unchanged re-save still passes */
    IF @Apply = 1 AND @NoChange = 0
        EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

    IF @Apply = 1 AND @NoChange = 0
    BEGIN
        UPDATE r
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        FROM dbo.CalibrationCycleGraphRemarks AS r
        JOIN #Old AS o ON o.CalibrationCycleGraphRemarkId = r.CalibrationCycleGraphRemarkId;

        INSERT dbo.CalibrationCycleGraphRemarks
              (OrderDetailsItemId, CalibrationCycleStartDate, RemarkTime, RemarkValue, RemarkText, CreatedByUserId)
        SELECT @OrderDetailsItemId, @CalibrationCycleStartDate, n.RemarkTime, n.RemarkValue, n.RemarkText, @UserId
        FROM #New AS n;
    END;

    COMMIT TRANSACTION;

    SELECT Outcome = CASE WHEN @NoChange = 1 THEN N'NoChange'
                          WHEN @Apply = 1    THEN N'Saved'
                          ELSE N'WouldSave' END,
           n.RemarkTime, n.RemarkValue, n.RemarkText
    FROM #New AS n
    ORDER BY n.RemarkTime, n.RemarkText;
END;
GO
