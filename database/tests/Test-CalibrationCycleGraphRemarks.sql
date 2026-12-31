/*
    MBA-1148: dbo.CalibrationCycleGraphRemarks, dbo.SaveCalibrationCycleGraphRemarks,
    dbo.GetCalibrationCycleGraphRemarks, and the graph-remarks steps of dbo.UpdateCalibrationCycle
    (a moved cycle takes them along) and dbo.DeleteCalibrationCycle (retired with it).
                                                                             Writes and rolls back.

      1  a dry run writes nothing
      2  a save writes the set (Hebrew text and the value kept); Get returns it with UTC times (Z)
      3  the same set again writes nothing
      4  an empty set clears the cycle's remarks and keeps the old rows as deleted
      5  a moved cycle takes its remarks to its new start
      6  a deleted cycle retires its remarks
      7  refusals (51000): a time with no Z, a misspelled key, an empty text, a cycle that does not exist
      8  nothing left behind

    Run on the local test copy, then STAGE:
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-CalibrationCycleGraphRemarks.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;

IF OBJECT_ID('tempdb..#Results') IS NOT NULL DROP TABLE #Results;
CREATE TABLE #Results (Step NVARCHAR(100), Result NVARCHAR(10), Detail NVARCHAR(1000));
IF OBJECT_ID('tempdb..#Saved') IS NOT NULL DROP TABLE #Saved;
CREATE TABLE #Saved (Outcome NVARCHAR(20), RemarkTime DATETIME2(3), RemarkValue DECIMAL(18,6), RemarkText NVARCHAR(1000));
IF OBJECT_ID('tempdb..#Got') IS NOT NULL DROP TABLE #Got;
CREATE TABLE #Got (Id INT, Line INT, CycleStart VARCHAR(30), RemarkTime VARCHAR(30), RemarkValue DECIMAL(18,6), RemarkText NVARCHAR(1000));
IF OBJECT_ID('tempdb..#Upd') IS NOT NULL DROP TABLE #Upd;
CREATE TABLE #Upd (Action NVARCHAR(10), CycleUid NVARCHAR(100), MovedPoints INT, MovedRemarks INT, MovedMarkers INT);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email IS NOT NULL ORDER BY ID);
DECLARE @Line INT, @Start DATETIME2(0), @End DATETIME2(0), @StatusId INT;

SELECT TOP (1) @Line = c.OrderDetailsItemId, @Start = c.CalibrationCycleStartDate,
       @End = c.CalibrationCycleEndDate, @StatusId = c.CalibrationCycleStatusId
FROM dbo.CalibrationCycles AS c
WHERE c.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS r WHERE r.OrderDetailsItemId = c.OrderDetailsItemId)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks AS g WHERE g.OrderDetailsItemId = c.OrderDetailsItemId)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles AS n
                  WHERE n.OrderDetailsItemId = c.OrderDetailsItemId
                    AND n.CalibrationCycleStartDate = DATEADD(SECOND, 1, c.CalibrationCycleStartDate))
ORDER BY c.CalibrationCycleStartDate DESC;

IF @Line IS NULL OR @Email IS NULL
BEGIN
    SELECT Step = N'0 a live cycle and a user to test with', Result = N'FAIL', Detail = N'';
    RETURN;
END;

DECLARE @T1 NVARCHAR(30) = CONVERT(NVARCHAR(23), DATEADD(MINUTE, 5, CAST(@Start AS DATETIME2(3))), 126) + N'Z';
DECLARE @T2 NVARCHAR(30) = CONVERT(NVARCHAR(23), DATEADD(MINUTE, 9, CAST(@Start AS DATETIME2(3))), 126) + N'Z';
DECLARE @Set NVARCHAR(MAX) = N'[{"Time":"' + @T1 + N'","Value":20.125,"Text":"דלת נפתחה"},{"Time":"' + @T2 + N'","Text":"second"}]';
DECLARE @NewStart DATETIME2(0) = DATEADD(SECOND, 1, @Start);
DECLARE @Ok1 BIT, @Ok2 BIT, @Ok3 BIT, @Ok4 BIT, @Ok5 BIT, @Ok6 BIT, @Ids NVARCHAR(MAX), @Err NVARCHAR(1000), @ErrStep NVARCHAR(10);

BEGIN TRY
    BEGIN TRANSACTION;

    SET @ErrStep = N'1';
    INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @Start, @Remarks = @Set, @Apply = 0;
    SET @Ok1 = IIF((SELECT COUNT(*) FROM #Saved WHERE Outcome = N'WouldSave') = 2
                   AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line), 1, 0);
    DELETE #Saved;

    SET @ErrStep = N'2';
    INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @Start, @Remarks = @Set, @Apply = 1;
    INSERT INTO #Got EXEC dbo.GetCalibrationCycleGraphRemarks @OrderDetailsItemId = @Line;
    SET @Ok2 = IIF((SELECT COUNT(*) FROM #Got) = 2
                   AND EXISTS (SELECT 1 FROM #Got WHERE RemarkText = N'דלת נפתחה' AND RemarkValue = 20.125 AND RemarkTime = @T1)
                   AND NOT EXISTS (SELECT 1 FROM #Got WHERE RemarkTime NOT LIKE '%Z'), 1, 0);
    DELETE #Saved;

    SET @ErrStep = N'3';
    SELECT @Ids = STRING_AGG(CAST(CalibrationCycleGraphRemarkId AS NVARCHAR(20)), N',') WITHIN GROUP (ORDER BY CalibrationCycleGraphRemarkId)
    FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line AND IsDeleted = 0;
    INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @Start, @Remarks = @Set, @Apply = 1;
    SET @Ok3 = IIF(NOT EXISTS (SELECT 1 FROM #Saved WHERE Outcome <> N'NoChange')
                   AND @Ids = (SELECT STRING_AGG(CAST(CalibrationCycleGraphRemarkId AS NVARCHAR(20)), N',') WITHIN GROUP (ORDER BY CalibrationCycleGraphRemarkId)
                               FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line), 1, 0);
    DELETE #Saved;

    SET @ErrStep = N'4';
    INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @Start, @Remarks = N'[]', @Apply = 1;
    SET @Ok4 = IIF(NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line AND IsDeleted = 0)
                   AND (SELECT COUNT(*) FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line AND IsDeleted = 1) = 2, 1, 0);
    INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @Start, @Remarks = @Set, @Apply = 1;
    DELETE #Saved;

    SET @ErrStep = N'5';
    INSERT INTO #Upd EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @Start, @CalibrationCycleStartDate = @NewStart,
         @CalibrationCycleEndDate = @End, @CalibrationCycleStatusId = @StatusId;
    SET @Ok5 = IIF((SELECT COUNT(*) FROM dbo.CalibrationCycleGraphRemarks
                    WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @NewStart AND IsDeleted = 0) = 2
                   AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks
                                   WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @Start AND IsDeleted = 0), 1, 0);

    SET @ErrStep = N'6';
    EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line, @CalibrationCycleStartDate = @NewStart;
    SET @Ok6 = IIF(NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line AND IsDeleted = 0), 1, 0);

    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = CONCAT(N'step ', @ErrStep, N': ', ERROR_NUMBER(), N' ', ERROR_MESSAGE());
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
END CATCH;

/* after the rollback: #Results is a temp table, and its rows would roll back with the cases */
INSERT INTO #Results VALUES (N'1 a dry run writes nothing', IIF(@Ok1 = 1, N'PASS', N'FAIL'), N'');
INSERT INTO #Results VALUES (N'2 a save writes the set; Get returns it with UTC times', IIF(@Ok2 = 1, N'PASS', N'FAIL'), N'');
INSERT INTO #Results VALUES (N'3 the same set again writes nothing', IIF(@Ok3 = 1, N'PASS', N'FAIL'), N'');
INSERT INTO #Results VALUES (N'4 an empty set clears, the old rows kept as deleted', IIF(@Ok4 = 1, N'PASS', N'FAIL'), N'');
INSERT INTO #Results VALUES (N'5 a moved cycle takes its remarks along', IIF(@Ok5 = 1, N'PASS', N'FAIL'), N'');
INSERT INTO #Results VALUES (N'6 a deleted cycle retires its remarks', IIF(@Ok6 = 1, N'PASS', N'FAIL'), N'');
IF @Err IS NOT NULL INSERT INTO #Results VALUES (N'0 error', N'FAIL', @Err);

/* 7. refusals: each throws before it writes anything */
DECLARE @Refusals TABLE (Name NVARCHAR(100), Remarks NVARCHAR(MAX), StartDate DATETIME2(0));
INSERT @Refusals VALUES
    (N'7a a time with no Z', N'[{"Time":"2026-12-22T07:58:00","Text":"no zone"}]', @Start),
    (N'7b a misspelled key', N'[{"Time":"2026-12-22T07:58:00Z","text":"x"}]', @Start),
    (N'7c an empty text', N'[{"Time":"2026-12-22T07:58:00Z","Text":""}]', @Start),
    (N'7d a cycle that does not exist', N'[]', '2000-01-01');
DECLARE @Name NVARCHAR(100), @Remarks NVARCHAR(MAX), @StartDate DATETIME2(0), @ErrNo INT;
DECLARE refusal CURSOR LOCAL FAST_FORWARD FOR SELECT Name, Remarks, StartDate FROM @Refusals;
OPEN refusal;
FETCH NEXT FROM refusal INTO @Name, @Remarks, @StartDate;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @ErrNo = NULL;
    BEGIN TRY
        INSERT INTO #Saved EXEC dbo.SaveCalibrationCycleGraphRemarks @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
             @CalibrationCycleStartDate = @StartDate, @Remarks = @Remarks, @Apply = 1;
    END TRY
    BEGIN CATCH
        SET @ErrNo = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    END CATCH;
    INSERT INTO #Results VALUES (@Name + N' is refused (51000)', IIF(@ErrNo = 51000, N'PASS', N'FAIL'), CONCAT(@ErrNo, N''));
    FETCH NEXT FROM refusal INTO @Name, @Remarks, @StartDate;
END;
CLOSE refusal;
DEALLOCATE refusal;

/* 8. Nothing left behind */
INSERT INTO #Results VALUES (N'8 rolled back',
    IIF(NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycleGraphRemarks WHERE OrderDetailsItemId = @Line), N'PASS', N'FAIL'), N'');

SELECT Step, Result, Detail FROM #Results ORDER BY Step;
