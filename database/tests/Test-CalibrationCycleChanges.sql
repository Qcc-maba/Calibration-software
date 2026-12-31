/*
    MBA-1012 5d-2c: dbo.GetCalibrationCycleChanges - when each cycle of a line last changed in the
    database, in UTC, deleted cycles included.                             Writes and rolls back.

    - A new cycle is returned with its id, not deleted, changed just now (UTC, with a Z).
    - MBA-1020: the stamps are stored in UTC, so a stored stamp is returned as it is, with a Z, in
      winter, in summer and in the hour that repeats when the clocks go back; no zone is guessed and
      every step holds on any server.
    - The latest change wins, whichever row holds it: the cycle, its markers, its special calculations
      (MBA-502), its remarks or its measurement points (live or soft-deleted); rows of another cycle on
      the line do not count.
    - A deleted cycle is returned with IsDeleted = 1 and its id.

    Run on STAGE:
        Invoke-CalibratorStageSqlFile.ps1 -Path database\tests\Test-CalibrationCycleChanges.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(200), Actual NVARCHAR(200),
                    Result NVARCHAR(10));
DROP TABLE IF EXISTS #C;
CREATE TABLE #C (CycleUid UNIQUEIDENTIFIER, IsDeleted BIT, LastChangedUtc VARCHAR(33));
DROP TABLE IF EXISTS #S;
CREATE TABLE #S (Outcome NVARCHAR(10), MarkerType NVARCHAR(20), Time1 DATETIME2(3), Time2 DATETIME2(3),
                 Time3 DATETIME2(3), PeakMode NVARCHAR(10), MinValue DECIMAL(18,6), MaxValue DECIMAL(18,6),
                 AverageValue DECIMAL(18,6), SecondaryMinValue DECIMAL(18,6), SecondaryMaxValue DECIMAL(18,6),
                 SecondaryAverageValue DECIMAL(18,6));
DECLARE @Returned TABLE (CycleUid UNIQUEIDENTIFIER);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID);
/* a live order line that already has cycles; the test's cycles go far in the future */
DECLARE @Line INT = (SELECT TOP (1) cc.OrderDetailsItemId FROM dbo.CalibrationCycles AS cc
                     JOIN dbo.OrderDetailsItems AS oi ON oi.OrderDetailsItemId = cc.OrderDetailsItemId
                     WHERE cc.IsDeleted = 0 ORDER BY cc.OrderDetailsItemId DESC);
/* any sensor that already has measurement points, for a points row */
DECLARE @Sensor INT = (SELECT TOP (1) SensorMeasurementDeviceId FROM dbo.MeasurmentPointsToCalibrationCycles);
DECLARE @T1 DATETIME2(0) = '2099-01-01T10:00:00', @T2 DATETIME2(0) = '2099-01-01T11:00:00';
DECLARE @U1 UNIQUEIDENTIFIER = NEWID(), @U2 UNIQUEIDENTIFIER = NEWID();
DECLARE @Got VARCHAR(33), @Deleted BIT, @Skew INT;

IF @Email IS NULL OR @Line IS NULL OR @Sensor IS NULL
BEGIN
    SELECT Test = N'0 prerequisites', Expected = N'user, line and sensor found',
           Actual = CONCAT(N'user ', @Email, N', line ', @Line, N', sensor ', @Sensor), Result = N'FAIL';
    RETURN;
END

/* MBA-1020: no zone check any more - the stamps are UTC on every server */

BEGIN TRANSACTION;

/* 1. A new cycle: its id, not deleted, changed just now in UTC */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1012 changes test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U1;
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = @T2, @CalibrationCycleName = N'MBA-1012 changes test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U2;

INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
SELECT @Got = LastChangedUtc, @Deleted = IsDeleted FROM #C WHERE CycleUid = @U1;
SET @Skew = ABS(DATEDIFF(SECOND, SYSUTCDATETIME(), CAST(REPLACE(@Got, 'Z', '') AS DATETIME2(3))));
INSERT @Out SELECT N'1 a new cycle: not deleted, changed now, UTC with a Z', N'0 | Z | <= 10 s',
    CONCAT(@Deleted, N' | ', RIGHT(@Got, 1), N' | ', CASE WHEN @Skew <= 10 THEN N'<= 10 s' ELSE CONCAT(@Skew, N' s') END), NULL;

/* 2. a stored UTC stamp comes back as it is, winter and summer */
UPDATE dbo.CalibrationCycles SET CreatedDate = '2026-01-15T12:00:00', UpdatedDate = NULL
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'2 winter: 12:00 UTC is returned as 12:00Z', '2026-01-15T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

UPDATE dbo.CalibrationCycles SET UpdatedDate = '2026-07-01T12:00:00'
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'2 summer: 12:00 UTC is returned as 12:00Z (UpdatedDate after CreatedDate)', '2026-07-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* 3. A later marker change counts: saved now, then dated */
INSERT #S EXEC dbo.SaveCalibrationCycleMarkers @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
    @CalibrationCycleStartDate = @T1,
    @Markers = N'[{"Type":"General","Time1":"2099-01-01T10:05:00Z"}]', @Apply = 1;
UPDATE dbo.CalibrationCycleMarkers SET CreatedDate = '2026-08-01T12:00:00', UpdatedDate = NULL
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'3 a later marker change counts', '2026-08-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* a soft-deleted marker's UpdatedDate counts too */
UPDATE dbo.CalibrationCycleMarkers SET IsDeleted = 1, UpdatedDate = '2026-08-02T12:00:00'
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'3 a soft-deleted marker counts', '2026-08-02T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* 4. A later remark counts */
INSERT INTO dbo.CalibrationRemarks (OrderDetailsItemId, Scope, CalibrationCycleStartDate, DisplayOrder, TextHEB, CreatedDate)
VALUES (@Line, N'Cycle', @T1, 1, N'MBA-1012 test', '2026-09-01T12:00:00');
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'4 a later remark counts', '2026-09-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* 5. A later measurement point counts (its column is CreateDate) */
INSERT INTO dbo.MeasurmentPointsToCalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate, SensorMeasurementDeviceId,
    MeasurmentPointName, MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber, CreateDate)
VALUES (@Line, @T1, @Sensor, N'MBA-1012 test', 0, 0, 1, '2026-10-01T12:00:00');
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'5 a later measurement point counts (its column is CreateDate)', '2026-10-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* 5b. A later special calculation counts (MBA-502), and so does its soft delete */
INSERT INTO dbo.CalibrationCycleSpecialCalculations (OrderDetailsItemId, CalibrationCycleStartDate, CalculationType,
    RangeStart, RangeEnd, ReferenceTemperature, ZValue, CreatedDate)
VALUES (@Line, @T1, N'F0', '2099-01-01T10:00:00', '2099-01-01T10:30:00', 121.1, 10, '2026-11-01T12:00:00');
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'5b a later special calculation counts', '2026-11-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

UPDATE dbo.CalibrationCycleSpecialCalculations SET IsDeleted = 1, UpdatedDate = '2026-11-02T12:00:00'
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'5b a soft-deleted special calculation counts', '2026-11-02T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U1), NULL;

/* 6. Another cycle's rows do not count: the second cycle, dated back, keeps its own date */
UPDATE dbo.CalibrationCycles SET CreatedDate = '2026-02-01T12:00:00', UpdatedDate = NULL
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'6 another cycle''s rows do not count', '2026-02-01T12:00:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U2), NULL;

/* 7. A stamp inside the hour that repeats in Israel is just a UTC instant: nothing to guess */
UPDATE dbo.CalibrationCycles SET CreatedDate = '2026-10-25T01:30:00', UpdatedDate = NULL
WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T2;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'7 a UTC stamp at 01:30 on 25 Oct 2026 is returned as it is', '2026-10-25T01:30:00Z',
    (SELECT LastChangedUtc FROM #C WHERE CycleUid = @U2), NULL;

/* 8. A deleted cycle is returned, with its id, deleted */
EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line, @CalibrationCycleStartDate = @T2;
DELETE #C; INSERT INTO #C EXEC dbo.GetCalibrationCycleChanges @OrderDetailsItemId = @Line;
SELECT @Got = LastChangedUtc, @Deleted = IsDeleted FROM #C WHERE CycleUid = @U2;
SET @Skew = ABS(DATEDIFF(SECOND, SYSUTCDATETIME(), CAST(REPLACE(@Got, 'Z', '') AS DATETIME2(3))));
INSERT @Out SELECT N'8 a deleted cycle: returned, deleted, changed now', N'1 | <= 10 s',
    CONCAT(@Deleted, N' | ', CASE WHEN @Skew <= 10 THEN N'<= 10 s' ELSE CONCAT(@Skew, N' s') END), NULL;
INSERT @Out SELECT N'8 one row per cycle', N'1', CAST((SELECT COUNT(*) FROM #C WHERE CycleUid = @U2) AS NVARCHAR(10)), NULL;

ROLLBACK TRANSACTION;

UPDATE @Out SET Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END;
SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
