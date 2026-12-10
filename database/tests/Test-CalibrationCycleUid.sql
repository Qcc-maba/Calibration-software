/*
    MBA-1012: every calibration cycle has its own id (CycleUid), and dbo.AddCalibrationCycle keeps
    the browser's.                                                         Writes and rolls back.

    - The column is filled on every row and unique; GetCalibrationCycles returns it.
    - AddCalibrationCycle: a new cycle takes the id sent and returns it; the same key written again
      keeps the first id; a soft-deleted row revived at the key takes the new id; no id (an app from
      before this change) gets a fresh one; an id another row has is not taken twice.
    - A writer that names no CycleUid (the app's old move, INSERT ... SELECT) still gets one.
    - The unique index refuses a second row with the same id.

    Run on STAGE:
        Invoke-CalibratorStageSqlFile.ps1 -Path database\tests\Test-CalibrationCycleUid.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @UserEmail NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users
                                    WHERE Email LIKE N'ezequiel[_]lo%@mba.co.il' ORDER BY ID);
DECLARE @Results TABLE (Step NVARCHAR(100), Result NVARCHAR(10), Detail NVARCHAR(300));
DECLARE @Returned TABLE (CycleUid UNIQUEIDENTIFIER);

/* A live order line that already has cycles; the test's cycles go far in the future */
DECLARE @Line INT = (SELECT TOP (1) cc.OrderDetailsItemId FROM dbo.CalibrationCycles AS cc
                     JOIN dbo.OrderDetailsItems AS oi ON oi.OrderDetailsItemId = cc.OrderDetailsItemId
                     WHERE cc.IsDeleted = 0 ORDER BY cc.OrderDetailsItemId DESC);
DECLARE @T1 DATETIME2(0) = '2099-01-01T10:00:00', @T2 DATETIME2(0) = '2099-01-01T11:00:00',
        @T3 DATETIME2(0) = '2099-01-01T12:00:00', @T4 DATETIME2(0) = '2099-01-01T13:00:00';
DECLARE @U1 UNIQUEIDENTIFIER = NEWID(), @U2 UNIQUEIDENTIFIER = NEWID(), @U3 UNIQUEIDENTIFIER = NEWID();
DECLARE @Got UNIQUEIDENTIFIER, @Stored UNIQUEIDENTIFIER;

/* 0. Prerequisites */
INSERT INTO @Results
SELECT N'0 user and line found', CASE WHEN @UserEmail IS NOT NULL AND @Line IS NOT NULL THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'line ', @Line);

/* 1. The column is on every row and unique */
INSERT INTO @Results
SELECT N'1 every row has a unique CycleUid',
       CASE WHEN COUNT(*) = COUNT(CycleUid) AND COUNT(*) = COUNT(DISTINCT CycleUid) THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(COUNT(*), N' rows, ', COUNT(DISTINCT CycleUid), N' distinct')
FROM dbo.CalibrationCycles;

BEGIN TRANSACTION;

/* 2. A new cycle takes the id sent, returns it, and GetCalibrationCycles shows it */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1012 test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U1;
SELECT @Got = CycleUid FROM @Returned; DELETE FROM @Returned;
SELECT @Stored = CycleUid FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
INSERT INTO @Results
SELECT N'2 new cycle keeps the id sent and returns it', CASE WHEN @Got = @U1 AND @Stored = @U1 THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'returned ', @Got, N', stored ', @Stored);

DECLARE @Listed TABLE (OrderDetailsItemId INT, CalibrationCycleStartDate DATETIME2(0), CycleUid UNIQUEIDENTIFIER);
DECLARE @Cycles TABLE (
    OrderDetailsItemId INT, CalibrationCycleStartDate DATETIME2(0), CalibrationCycleEndDate DATETIME2(0),
    CalibrationCycleStatusId INT, CreatedUserID INT, CycleNumber BIGINT, CalibrationCycleName NVARCHAR(200),
    UnitId INT, UnitName NVARCHAR(200), TestedValue DECIMAL(18,6), SpecificationReferenceIds NVARCHAR(100),
    SpecificationReferences NVARCHAR(MAX), SpecificationReferencesEn NVARCHAR(MAX), CalibrationCycleNameStatusId INT,
    ToleranceValue DECIMAL(18,6), ToleranceStart DECIMAL(18,6), ToleranceEnd DECIMAL(18,6), Resolution DECIMAL(18,6),
    Uncertainty DECIMAL(18,6), StabilityThreshold DECIMAL(18,6), UniformityThreshold DECIMAL(18,6),
    DisplayValue DECIMAL(18,6), DisplayResolution DECIMAL(18,6), IsDisplayEnabled BIT, IsTargetValueEnabled BIT,
    ControllerTypeStatusId INT, ControllerManufacturer NVARCHAR(100), ControllerModel NVARCHAR(100),
    CalculationResolution DECIMAL(18,6), SecondaryUnitId INT, SecondaryUnitName NVARCHAR(200),
    SecondaryTestedValue DECIMAL(18,6), SecondaryToleranceValue DECIMAL(18,6), SecondaryToleranceStart DECIMAL(18,6),
    SecondaryToleranceEnd DECIMAL(18,6), SecondaryResolution DECIMAL(18,6), SecondaryUncertainty DECIMAL(18,6),
    SecondaryStabilityThreshold DECIMAL(18,6), SecondaryUniformityThreshold DECIMAL(18,6),
    SecondaryDisplayValue DECIMAL(18,6), SecondaryDisplayResolution DECIMAL(18,6), SecondaryIsDisplayEnabled BIT,
    SecondaryIsTargetValueEnabled BIT, SecondaryCalculationResolution DECIMAL(18,6), CycleUid UNIQUEIDENTIFIER);
INSERT INTO @Cycles EXEC dbo.GetCalibrationCycles @OrderDetailsItemId = @Line;
INSERT INTO @Results
SELECT N'2b GetCalibrationCycles returns CycleUid',
       CASE WHEN EXISTS (SELECT 1 FROM @Cycles WHERE CalibrationCycleStartDate = @T1 AND CycleUid = @U1)
                 AND NOT EXISTS (SELECT 1 FROM @Cycles WHERE CycleUid IS NULL) THEN N'PASS' ELSE N'FAIL' END,
       CONCAT((SELECT COUNT(*) FROM @Cycles), N' cycles listed');

/* 3. The same key written again keeps the first id */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1012 test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U2;
SELECT @Got = CycleUid FROM @Returned; DELETE FROM @Returned;
SELECT @Stored = CycleUid FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
INSERT INTO @Results
SELECT N'3 live cycle written again keeps its id', CASE WHEN @Got = @U1 AND @Stored = @U1 THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'returned ', @Got);

/* 4. Soft-deleted, then added again at the key: a new cycle, so the new id */
EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1;
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1012 test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U2;
SELECT @Got = CycleUid FROM @Returned; DELETE FROM @Returned;
INSERT INTO @Results
SELECT N'4 revived row takes the new id',
       CASE WHEN @Got = @U2 AND EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line
                                         AND CalibrationCycleStartDate = @T1 AND IsDeleted = 0 AND CycleUid = @U2)
            THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'returned ', @Got);

/* 5. No id sent: a fresh one */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T2, @CalibrationCycleEndDate = @T2, @CalibrationCycleName = N'MBA-1012 test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL;
SELECT @Got = CycleUid FROM @Returned; DELETE FROM @Returned;
INSERT INTO @Results
SELECT N'5 no id sent gets a fresh one', CASE WHEN @Got IS NOT NULL AND @Got NOT IN (@U1, @U2) THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'returned ', @Got);

/* 6. An id another row already has is not taken twice */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @UserEmail, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T3, @CalibrationCycleEndDate = @T3, @CalibrationCycleName = N'MBA-1012 test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U2;
SELECT @Got = CycleUid FROM @Returned; DELETE FROM @Returned;
INSERT INTO @Results
SELECT N'6 an id in use elsewhere is replaced', CASE WHEN @Got IS NOT NULL AND @Got <> @U2 THEN N'PASS' ELSE N'FAIL' END,
       CONCAT(N'returned ', @Got);

/* 7. A writer that names no CycleUid (the app's old move) still gets one */
INSERT INTO dbo.CalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate, CalibrationCycleEndDate,
                                   CreatedUserID, CalibrationCycleName)
VALUES (@Line, @T4, @T4, (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @UserEmail), N'MBA-1012 test');
INSERT INTO @Results
SELECT N'7 insert without CycleUid gets the default',
       CASE WHEN EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line
                         AND CalibrationCycleStartDate = @T4 AND CycleUid IS NOT NULL) THEN N'PASS' ELSE N'FAIL' END, N'';

/* 8. The unique index refuses a second row with the same id (XACT_ABORT off, so the expected
   error does not doom the transaction) */
SET XACT_ABORT OFF;
BEGIN TRY
    UPDATE dbo.CalibrationCycles SET CycleUid = @U2 WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T4;
    INSERT INTO @Results VALUES (N'8 duplicate id refused', N'FAIL', N'the update went through');
END TRY
BEGIN CATCH
    INSERT INTO @Results VALUES (N'8 duplicate id refused', CASE WHEN ERROR_NUMBER() IN (2601, 2627) THEN N'PASS' ELSE N'FAIL' END,
                                 CONCAT(ERROR_NUMBER(), N' ', LEFT(ERROR_MESSAGE(), 200)));
END CATCH;

ROLLBACK TRANSACTION;

INSERT INTO @Results
SELECT N'9 rolled back', CASE WHEN NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line
                                                AND CalibrationCycleStartDate >= '2099-01-01') THEN N'PASS' ELSE N'FAIL' END, N'';

SELECT Step, Result, Detail FROM @Results ORDER BY Step;
