/*
    MBA-1011: dbo.UpdateCalibrationCycle - the wizard's cycle update, moved out of the app's inline SQL.
                                                                             Writes and rolls back.

    Every case runs in its own transaction and is rolled back:
      1  same start: the fields are written, the id stays, nothing moves
      2  new start: a new row with the cycle's id, every setting, its creator and creation date;
         the old row is soft-deleted under a fresh id; points, remarks and markers follow
      3  new start onto a soft-deleted row: the row is revived and overwritten from the moving cycle
         (settings, creator, date), and markers left live on it are retired
      4  a live cycle at the new start: 51041
      5  no live cycle at the original start: 51040
      6  report being updated (Open revision): an unchanged re-save passes; a change or a move: 55001
      7  one result row: the Move* procedures called inside return none (@ReturnResult = 0)

    Cases 2 and 3 compare EVERY column of dbo.CalibrationCycles between the moving cycle and the row it
    lands on, except the key, the id, the soft-delete / update stamps and the fields passed in. A column
    added later that the move does not copy fails here - and "0 fixture fills every column" fails
    first, until the fixture (@Seed) gives the new column a value.

    Run on the local test copy, then STAGE:
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-UpdateCalibrationCycle.sql
        Invoke-CalibratorStageSqlFile.ps1 -Path database\tests\Test-UpdateCalibrationCycle.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;

IF OBJECT_ID('tempdb..#Ctx') IS NOT NULL DROP TABLE #Ctx;
IF OBJECT_ID('tempdb..#Results') IS NOT NULL DROP TABLE #Results;
IF OBJECT_ID('tempdb..#R') IS NOT NULL DROP TABLE #R;

CREATE TABLE #Results (Step NVARCHAR(100), Result NVARCHAR(10), Detail NVARCHAR(1000));
CREATE TABLE #R (Action NVARCHAR(10), CycleUid UNIQUEIDENTIFIER, MovedPoints INT, MovedRemarks INT, MovedMarkers INT,
                 MovedSpecialCalculations INT);

/* the user who moves (any with an e-mail), another user who created the cycle, a live order line with
   no report being updated, and a status / unit / sensor for the foreign keys */
SELECT
    UserEmail     = (SELECT TOP (1) Email FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID),
    UserId        = (SELECT TOP (1) ID FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID),
    OtherUserId   = (SELECT TOP (1) ID FROM dbo.Users
                     WHERE ID <> (SELECT TOP (1) ID FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID) ORDER BY ID),
    Line          = (SELECT TOP (1) oi.OrderDetailsItemId FROM dbo.OrderDetailsItems AS oi
                     WHERE oi.IsDeleted = 0
                       AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS r
                                       WHERE r.OrderDetailsItemId = oi.OrderDetailsItemId AND r.Status = N'Open')
                     ORDER BY oi.OrderDetailsItemId DESC),
    StatusId      = (SELECT TOP (1) StatusId FROM dbo.Statuses ORDER BY StatusId),
    OtherStatusId = (SELECT TOP (1) StatusId FROM dbo.Statuses ORDER BY StatusId DESC),
    UnitId        = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits ORDER BY MeasurementDeviceUnitId),
    OtherUnitId   = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits ORDER BY MeasurementDeviceUnitId DESC),
    /* a third status and unit, so a revive is seen to write the values passed - not the source's, not the deleted row's */
    ThirdStatusId = (SELECT StatusId FROM dbo.Statuses ORDER BY StatusId OFFSET 1 ROWS FETCH NEXT 1 ROWS ONLY),
    ThirdUnitId   = (SELECT MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits ORDER BY MeasurementDeviceUnitId OFFSET 1 ROWS FETCH NEXT 1 ROWS ONLY),
    OrderDetailId = CAST(NULL AS INT),
    T1            = CAST('2099-02-01T10:00:00' AS DATETIME2(0)),
    T2            = CAST('2099-02-01T11:00:00' AS DATETIME2(0))
INTO #Ctx;

UPDATE #Ctx SET OrderDetailId = (SELECT TOP (1) oi.OrderDetailId FROM dbo.OrderDetailsItems AS oi
                                 WHERE oi.OrderDetailsItemId = #Ctx.Line ORDER BY oi.OrderDetailId);


/*
    @Seed: a live cycle at @Start on the test line with EVERY column filled (creator: the other user,
    created 2026-01-01), plus one measurement point, one cycle remark and one General marker.
    @Variant 2 gives different values, for the soft-deleted row a revive must overwrite.
    (sp_executesql text, not a #procedure: the test runners send each GO batch on its own.)
*/
DECLARE @Seed NVARCHAR(MAX) = N'    DECLARE @Line INT, @Creator INT, @Status INT, @Unit INT;
    SELECT @Line = Line,
           @Creator = IIF(@Variant = 1, COALESCE(OtherUserId, UserId), UserId),
           @Status = IIF(@Variant = 1, StatusId, OtherStatusId),
           @Unit = IIF(@Variant = 1, UnitId, OtherUnitId)
    FROM #Ctx;

    INSERT INTO dbo.CalibrationCycles
        (OrderDetailsItemId, CalibrationCycleStartDate, CalibrationCycleEndDate, CalibrationCycleStatusId,
         CreatedUserID, CreatedDate, CalibrationCycleName, UnitId, TestedValue, SpecificationReferenceIds,
         CalibrationCycleNameStatusId,
         ToleranceValue, ToleranceStart, ToleranceEnd, Resolution, Uncertainty, StabilityThreshold,
         UniformityThreshold, DisplayValue, DisplayResolution, IsDisplayEnabled, IsTargetValueEnabled,
         ControllerTypeStatusId, ControllerManufacturer, ControllerModel, CalculationResolution,
         SecondaryUnitId, SecondaryTestedValue, SecondaryToleranceValue, SecondaryToleranceStart,
         SecondaryToleranceEnd, SecondaryResolution, SecondaryUncertainty, SecondaryStabilityThreshold,
         SecondaryUniformityThreshold, SecondaryDisplayValue, SecondaryDisplayResolution,
         SecondaryIsDisplayEnabled, SecondaryIsTargetValueEnabled, SecondaryCalculationResolution,
         UpdatedDate, UpdateUserID)
    VALUES
        (@Line, @Start, DATEADD(MINUTE, 30, @Start), @Status,
         @Creator, IIF(@Variant = 1, ''2026-01-01T08:00:00'', ''2025-01-01T08:00:00''),
         CONCAT(N''MBA-1011 test '', @Variant), @Unit, 20 + @Variant, CONCAT(N''1,'', @Variant), @Status,
         50 + @Variant, -1 - @Variant, 1 + @Variant, 0.1 * @Variant, 0.2 * @Variant, 0.3 * @Variant,
         0.4 * @Variant, 21 + @Variant, 0.01 * @Variant, IIF(@Variant = 1, 1, 0), IIF(@Variant = 1, 0, 1),
         @Status, CONCAT(N''Maker '', @Variant), CONCAT(N''Model '', @Variant), 0.05 * @Variant,
         @Unit, 60 + @Variant, 3 + @Variant, -2 - @Variant,
         2 + @Variant, 0.5 * @Variant, 0.6 * @Variant, 0.7 * @Variant,
         0.8 * @Variant, 61 + @Variant, 0.02 * @Variant,
         IIF(@Variant = 1, 0, 1), IIF(@Variant = 1, 1, 0), 0.03 * @Variant,
         ''2026-01-02T08:00:00'', @Creator);

    INSERT INTO dbo.MeasurmentPointsToCalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate,
        SensorMeasurementDeviceId, MeasurmentPointName, MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber)
    VALUES (@Line, @Start, COALESCE((SELECT TOP (1) SensorMeasurementDeviceId FROM dbo.MeasurmentPointsToCalibrationCycles
                                     ORDER BY MeasurmentPointsToCalibrationCycleId DESC), 0),
            CONCAT(N''MBA-1011 point '', @Variant), 0, 0, 1);

    INSERT INTO dbo.CalibrationRemarks (OrderDetailsItemId, Scope, CalibrationCycleStartDate, DisplayOrder, TextHEB)
    VALUES (@Line, N''Cycle'', @Start, 1, CONCAT(N''MBA-1011 remark '', @Variant));

    INSERT INTO dbo.CalibrationCycleMarkers (OrderDetailsItemId, CalibrationCycleStartDate, MarkerType, Time1)
    VALUES (@Line, @Start, N''General'', DATEADD(MINUTE, 5 * @Variant, @Start));
';
DECLARE @SeedParams NVARCHAR(200) = N'@Start DATETIME2(0), @Variant INT';

/*
    @Compare: which columns of the row at @To differ from the moving cycle's (now soft-deleted) row at
    @From - every column but the excluded ones. Empty = the move carried everything.
*/
DECLARE @Compare NVARCHAR(MAX) = CONCAT(
    N'SELECT @Differs = CONCAT(N'''', ',
    (SELECT STRING_AGG(CAST(CONCAT(N'IIF(EXISTS (SELECT o.', QUOTENAME(name), N' INTERSECT SELECT n.', QUOTENAME(name),
                                   N'), N'''', N''', name, N' '')') AS NVARCHAR(MAX)), N', ')
     FROM sys.columns
     WHERE object_id = OBJECT_ID('dbo.CalibrationCycles')
       AND name NOT IN (N'CalibrationCycleStartDate', N'CycleUid', N'IsDeleted', N'UpdatedDate', N'UpdateUserID',
                        N'CalibrationCycleEndDate', N'CalibrationCycleStatusId', N'CalibrationCycleName', N'UnitId',
                        N'TestedValue', N'SpecificationReferenceIds', N'CalibrationCycleNameStatusId')),
    N') FROM dbo.CalibrationCycles AS o JOIN dbo.CalibrationCycles AS n ON n.OrderDetailsItemId = o.OrderDetailsItemId
        WHERE o.OrderDetailsItemId = @Line AND o.CalibrationCycleStartDate = @From AND n.CalibrationCycleStartDate = @To;');
DECLARE @CompareParams NVARCHAR(200) = N'@Line INT, @From DATETIME2(0), @To DATETIME2(0), @Differs NVARCHAR(MAX) OUTPUT';

DECLARE @UserEmail NVARCHAR(255), @UserId INT, @OtherUserId INT, @Line INT, @OrderDetailId INT,
        @StatusId INT, @UnitId INT, @OtherStatusId INT, @OtherUnitId INT, @ThirdStatusId INT, @ThirdUnitId INT, @T1 DATETIME2(0), @T2 DATETIME2(0);
SELECT @UserEmail = UserEmail, @UserId = UserId, @OtherUserId = OtherUserId, @Line = Line,
       @OrderDetailId = OrderDetailId, @StatusId = StatusId, @UnitId = UnitId, @OtherStatusId = OtherStatusId, @OtherUnitId = OtherUnitId,
       @ThirdStatusId = ThirdStatusId, @ThirdUnitId = ThirdUnitId, @T1 = T1, @T2 = T2
FROM #Ctx;

DECLARE @Err NVARCHAR(4000), @ErrNo INT, @Uid UNIQUEIDENTIFIER, @Differs NVARCHAR(MAX), @Detail NVARCHAR(1000),
        @Ok BIT, @Sql NVARCHAR(MAX), @Nulls NVARCHAR(MAX), @Ok2 BIT, @Detail2 NVARCHAR(1000);

/* 0. Prerequisites - without them nothing below can run */
INSERT INTO #Results
SELECT N'0 user, other user, line, status and unit found',
       IIF(@UserEmail IS NOT NULL AND @OtherUserId IS NOT NULL AND @Line IS NOT NULL AND @OrderDetailId IS NOT NULL
           AND @StatusId IS NOT NULL AND @UnitId IS NOT NULL
           AND @ThirdStatusId NOT IN (@StatusId, @OtherStatusId) AND @ThirdUnitId NOT IN (@UnitId, @OtherUnitId)
           AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line
                           AND CalibrationCycleStartDate >= '2099-01-01'), N'PASS', N'FAIL'),
       CONCAT(N'line ', @Line, N', user ', @UserId, N', creator ', @OtherUserId);
IF EXISTS (SELECT 1 FROM #Results WHERE Result = N'FAIL')
BEGIN
    SELECT Step, Result, Detail FROM #Results ORDER BY Step;
    RETURN;
END

/* 0b. The fixture fills every column the move must carry (a new column fails here until @Seed sets it) */
BEGIN TRANSACTION;
EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
SELECT @Sql = CONCAT(N'SELECT @N = CONCAT(N'''', ',
                     STRING_AGG(CAST(CONCAT(N'IIF(', QUOTENAME(name), N' IS NULL, N''', name, N' '', N'''')') AS NVARCHAR(MAX)), N', '),
                     N') FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @L AND CalibrationCycleStartDate = @A;')
FROM sys.columns
WHERE object_id = OBJECT_ID('dbo.CalibrationCycles') AND is_nullable = 1
  AND name NOT IN (N'UpdatedDate', N'UpdateUserID');
EXEC sys.sp_executesql @Sql, N'@L INT, @A DATETIME2(0), @N NVARCHAR(MAX) OUTPUT', @L = @Line, @A = @T1, @N = @Nulls OUTPUT;
ROLLBACK TRANSACTION;
INSERT INTO #Results
SELECT N'0b fixture fills every column', IIF(@Nulls = N'', N'PASS', N'FAIL'), CONCAT(N'empty: ', NULLIF(@Nulls, N''));

/* 1. Same start: the fields are written, the id stays, nothing moves */
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    SET @Uid = (SELECT CycleUid FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1);
    DELETE #R;
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = '2099-02-01T10:45:00',
         @CalibrationCycleStatusId = @StatusId, @CalibrationCycleName = N'MBA-1011 renamed', @UnitId = @UnitId,
         @TestedValue = 25.5, @SpecificationReferenceIds = N'7', @CalibrationCycleNameStatusId = NULL;
    SELECT @Ok = IIF(EXISTS (SELECT 1 FROM #R WHERE Action = N'Updated' AND CycleUid = @Uid
                             AND MovedPoints = 0 AND MovedRemarks = 0 AND MovedMarkers = 0)
                     AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 0
                                   AND CycleUid = @Uid AND CalibrationCycleEndDate = '2099-02-01T10:45:00'
                                   AND CalibrationCycleName = N'MBA-1011 renamed' AND TestedValue = 25.5
                                   AND SpecificationReferenceIds = N'7' AND CalibrationCycleNameStatusId IS NULL
                                   AND ToleranceValue = 51 AND UpdateUserID = @UserId
                                   AND UpdatedDate >= DATEADD(MINUTE, -1, SYSUTCDATETIME()))
                     AND (SELECT COUNT(*) FROM #R) = 1
                     AND (SELECT COUNT(*) FROM dbo.CalibrationCycles
                          WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate >= '2099-01-01') = 1, 1, 0),
           @Detail = (SELECT CONCAT(Action, N' ', MovedPoints, N'/', MovedRemarks, N'/', MovedMarkers) FROM #R);
    ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'1 same start updates in place', IIF(@Ok = 1, N'PASS', N'FAIL'), @Detail;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'1 same start updates in place', N'FAIL', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH;

/* 2. New start: a new row with the cycle's id and every setting; points, remarks and markers follow */
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    SET @Uid = (SELECT CycleUid FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1);
    DELETE #R;
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = '2099-02-01T11:30:00',
         @CalibrationCycleStatusId = @OtherStatusId, @CalibrationCycleName = N'MBA-1011 moved', @UnitId = @OtherUnitId,
         @TestedValue = 30, @SpecificationReferenceIds = N'1,2', @CalibrationCycleNameStatusId = @StatusId;
    SET @Differs = N'(rows not found)';
    EXEC sys.sp_executesql @Compare, @CompareParams, @Line = @Line, @From = @T1, @To = @T2, @Differs = @Differs OUTPUT;
    SELECT @Ok = IIF(EXISTS (SELECT 1 FROM #R WHERE Action = N'Moved' AND CycleUid = @Uid
                             AND MovedPoints = 1 AND MovedRemarks = 1 AND MovedMarkers = 1)
                     AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0
                                   AND CycleUid = @Uid AND CalibrationCycleStatusId = @OtherStatusId AND UnitId = @OtherUnitId AND CalibrationCycleEndDate = '2099-02-01T11:30:00'
                                   AND CalibrationCycleName = N'MBA-1011 moved' AND TestedValue = 30
                                   AND SpecificationReferenceIds = N'1,2' AND CalibrationCycleNameStatusId = @StatusId
                                   AND UpdateUserID = @UserId AND UpdatedDate >= DATEADD(MINUTE, -1, SYSUTCDATETIME()))
                     AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 1
                                   AND CycleUid <> @Uid AND UpdateUserID = @UserId), 1, 0),
           @Detail2 = (SELECT CONCAT(Action, N' ', MovedPoints, N'/', MovedRemarks, N'/', MovedMarkers, N', ',
                                     COUNT(*) OVER (), N' row(s)') FROM #R);
    SET @Ok2 = IIF(@Ok = 1 AND (SELECT COUNT(*) FROM #R) = 1, 1, 0);
    SELECT @Detail = CONCAT(
        (SELECT COUNT(*) FROM dbo.MeasurmentPointsToCalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0), N'/',
        (SELECT COUNT(*) FROM dbo.CalibrationRemarks WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0), N'/',
        (SELECT COUNT(*) FROM dbo.CalibrationCycleMarkers WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0), N' at the new start, ',
        (SELECT COUNT(*) FROM dbo.MeasurmentPointsToCalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 0)
      + (SELECT COUNT(*) FROM dbo.CalibrationRemarks WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 0)
      + (SELECT COUNT(*) FROM dbo.CalibrationCycleMarkers WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 0),
        N' left behind');
    ROLLBACK TRANSACTION;
    /* after the rollback: #Results is a temp table, and its rows would roll back with the case */
    INSERT INTO #Results SELECT N'2a move: new row has the id, old row deleted under a fresh one',
                                IIF(@Ok2 = 1, N'PASS', N'FAIL'), @Detail2;
    INSERT INTO #Results SELECT N'2b move: every column carried (incl. creator and date)',
                                IIF(@Differs = N'', N'PASS', N'FAIL'), CONCAT(N'differs: ', NULLIF(@Differs, N''));
    INSERT INTO #Results SELECT N'2c move: points, remarks and markers follow',
                                IIF(@Detail = N'1/1/1 at the new start, 0 left behind', N'PASS', N'FAIL'), @Detail;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'2 move', N'FAIL', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH;

/* 3. New start onto a soft-deleted row: revived and overwritten from the moving cycle; its stale marker retired */
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T2, @Variant = 2;
    /* soft-deleted the way the wizard leaves it, but with a marker still live on it (MoveCalibrationCycleMarkers' case) */
    UPDATE dbo.CalibrationCycles SET IsDeleted = 1 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2;
    UPDATE dbo.MeasurmentPointsToCalibrationCycles SET IsDeleted = 1 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2;
    UPDATE dbo.CalibrationRemarks SET IsDeleted = 1 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2;
    SET @Uid = (SELECT CycleUid FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1);
    DELETE #R;
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = '2099-02-01T11:40:00',
         @CalibrationCycleStatusId = @ThirdStatusId, @CalibrationCycleName = N'MBA-1011 revived', @UnitId = @ThirdUnitId,
         @TestedValue = 31, @SpecificationReferenceIds = NULL, @CalibrationCycleNameStatusId = NULL;
    SET @Differs = N'(rows not found)';
    EXEC sys.sp_executesql @Compare, @CompareParams, @Line = @Line, @From = @T1, @To = @T2, @Differs = @Differs OUTPUT;
    SELECT @Ok = IIF(EXISTS (SELECT 1 FROM #R WHERE Action = N'Revived' AND CycleUid = @Uid
                             AND MovedPoints = 1 AND MovedRemarks = 1 AND MovedMarkers = 1)
                     AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0
                                   AND CycleUid = @Uid AND CalibrationCycleEndDate = '2099-02-01T11:40:00'
                                   AND CalibrationCycleStatusId = @ThirdStatusId AND UnitId = @ThirdUnitId AND CalibrationCycleName = N'MBA-1011 revived' AND TestedValue = 31
                                   AND SpecificationReferenceIds IS NULL AND CalibrationCycleNameStatusId IS NULL)
                     AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1 AND IsDeleted = 1
                                   AND CycleUid <> @Uid)
                     AND (SELECT COUNT(*) FROM #R) = 1, 1, 0),
           @Detail = CONCAT((SELECT CONCAT(Action, N' ', MovedPoints, N'/', MovedRemarks, N'/', MovedMarkers) FROM #R),
                            N'; live at the new start: ',
                            (SELECT COUNT(*) FROM dbo.MeasurmentPointsToCalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0), N'/',
                            (SELECT COUNT(*) FROM dbo.CalibrationRemarks WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0), N'/',
                            (SELECT COUNT(*) FROM dbo.CalibrationCycleMarkers WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2 AND IsDeleted = 0),
                            N', the moved marker: ',
                            (SELECT COUNT(*) FROM dbo.CalibrationCycleMarkers WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2
                             AND IsDeleted = 0 AND Time1 = DATEADD(MINUTE, 5, @T1)));
    ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'3a revive: deleted row takes the cycle, its id and its points/remarks/markers',
                                IIF(@Ok = 1 AND @Detail LIKE N'%live at the new start: 1/1/1, the moved marker: 1', N'PASS', N'FAIL'), @Detail;
    INSERT INTO #Results SELECT N'3b revive: every column overwritten (incl. creator and date)',
                                IIF(@Differs = N'', N'PASS', N'FAIL'), CONCAT(N'differs: ', NULLIF(@Differs, N''));
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'3 revive', N'FAIL', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH;

/* 4. A live cycle at the new start: 51041 (the refusal only: the rollback leaves nothing to compare) */
SELECT @ErrNo = NULL, @Err = N'(no error)';
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T2, @Variant = 2;
    DELETE #R;
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = '2099-02-01T11:30:00',
         @CalibrationCycleStatusId = @StatusId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
END CATCH;
INSERT INTO #Results
SELECT N'4 live cycle at the new start: 51041',
       IIF(@ErrNo = 51041 AND @Err = N'Calibration cycle start time already exists for this device', N'PASS', N'FAIL'),
       CONCAT(@ErrNo, N' ', @Err);

/* 5. No live cycle at the original start: 51040 (same start, and a move) */
SELECT @ErrNo = NULL, @Err = N'(no error)', @Detail = N'';
BEGIN TRY
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = '2099-02-01T10:30:00',
         @CalibrationCycleStatusId = @StatusId;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
END CATCH;
SET @Detail = CONCAT(@ErrNo, N' ', @Err);
SELECT @Ok = IIF(@ErrNo = 51040 AND @Err = N'Calibration cycle to update was not found', 1, 0), @ErrNo = NULL, @Err = N'(no error)';
BEGIN TRY
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = '2099-02-01T11:30:00',
         @CalibrationCycleStatusId = @StatusId;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
END CATCH;
INSERT INTO #Results
SELECT N'5 no live cycle at the original start: 51040',
       IIF(@Ok = 1 AND @ErrNo = 51040 AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line
                                                      AND CalibrationCycleStartDate >= '2099-01-01'), N'PASS', N'FAIL'),
       CONCAT(@Detail, N' | ', @ErrNo, N' ', @Err);

/* 6. Report being updated: an unchanged re-save passes, a change or a move is refused (55001) */
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    INSERT INTO dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@OrderDetailId, @Line, 99, @UserId, @UserId);
    DELETE #R;
    /* the same values @Seed wrote */
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = '2099-02-01T10:30:00',
         @CalibrationCycleStatusId = @StatusId, @CalibrationCycleName = N'MBA-1011 test 1', @UnitId = @UnitId,
         @TestedValue = 21, @SpecificationReferenceIds = N'1,1', @CalibrationCycleNameStatusId = @StatusId;
    SET @Detail = (SELECT Action FROM #R);
    ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'6a report being updated: unchanged re-save passes',
                                IIF(@Detail = N'Updated', N'PASS', N'FAIL'), @Detail;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    INSERT INTO #Results SELECT N'6a report being updated: unchanged re-save passes', N'FAIL', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH;

SELECT @ErrNo = NULL, @Err = N'(no error)';
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    INSERT INTO dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@OrderDetailId, @Line, 99, @UserId, @UserId);
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = '2099-02-01T10:30:00',
         @CalibrationCycleStatusId = @StatusId, @CalibrationCycleName = N'MBA-1011 changed', @UnitId = @UnitId,
         @TestedValue = 21, @SpecificationReferenceIds = N'1,1', @CalibrationCycleNameStatusId = @StatusId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
END CATCH;
INSERT INTO #Results SELECT N'6b report being updated: a change is refused (55001)',
                            IIF(@ErrNo = 55001, N'PASS', N'FAIL'), CONCAT(@ErrNo, N' ', LEFT(@Err, 200));

SELECT @ErrNo = NULL, @Err = N'(no error)';
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC sys.sp_executesql @Seed, @SeedParams, @Start = @T1, @Variant = 1;
    INSERT INTO dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@OrderDetailId, @Line, 99, @UserId, @UserId);
    INSERT INTO #R
    EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
         @OriginalStartDate = @T1, @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = '2099-02-01T10:30:00',
         @CalibrationCycleStatusId = @StatusId, @CalibrationCycleName = N'MBA-1011 test 1', @UnitId = @UnitId,
         @TestedValue = 21, @SpecificationReferenceIds = N'1,1', @CalibrationCycleNameStatusId = @StatusId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
END CATCH;
INSERT INTO #Results SELECT N'6c report being updated: a move is refused (55001)',
                            IIF(@ErrNo = 55001, N'PASS', N'FAIL'), CONCAT(@ErrNo, N' ', LEFT(@Err, 200));

/* 7. The move procedures stay quiet when asked, so the update returns its row only (cases 1-3 check
   the one row: a second result set would add a row to #R, or fail the INSERT ... EXEC) */
INSERT INTO #Results
SELECT N'7 Move* procedures take @Moved OUTPUT and @ReturnResult',
       IIF(COUNT(*) = 4, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' of 4 parameters')
FROM sys.parameters
WHERE object_id IN (OBJECT_ID('dbo.MoveCalibrationCycleRemarks'), OBJECT_ID('dbo.MoveCalibrationCycleMarkers'))
  AND name IN (N'@Moved', N'@ReturnResult');

/* 8. Nothing left behind */
INSERT INTO #Results
SELECT N'8 rolled back',
       IIF(NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate >= '2099-01-01')
           AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision WHERE OrderDetailsItemId = @Line AND UpdateLevel = 99),
           N'PASS', N'FAIL'), N'';

SELECT Step, Result, Detail FROM #Results ORDER BY Step;
