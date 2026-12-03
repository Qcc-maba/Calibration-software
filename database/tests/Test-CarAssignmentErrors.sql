/*
    Tests for error handling in the car assignment writes                              MBA-1046
        dbo.AssignCarToOrder, dbo.RemoveCarAssignment
    ---------------------------------------------------------------------------------------------
    What is checked: when a statement inside either procedure fails, the caller gets the error
    and nothing the procedure wrote is kept. Before MBA-1046:
      - AssignCarToOrder rolled back and returned success (the app showed a saved assignment
        that was not there);
      - RemoveCarAssignment kept the statements that did succeed (calibrator and equipment
        unassigned, car still assigned) and returned the error.

    The failure is injected with a CHECK constraint added WITH NOCHECK, so it fires only on the
    row the procedure writes. Constraint and fixture changes run inside one transaction per case
    and are rolled back, so the file leaves the database as it found it. It does DDL on live
    tables while it runs, so it refuses STAGE and PROD: run it on a local copy
    (Invoke-CalibratorStageLocalSqlFile.ps1).

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the case.
    Fixtures come from the data, never hard-coded ids.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

IF DB_NAME() IN (N'Calibrator', N'CalibratorProd')
    THROW 51000, 'Test-CarAssignmentErrors adds constraints to live tables: run it on a local copy only.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(20));

/* ---------------------------------------------------------------------------------------------
   Fixtures: an active car-day of an active order that has an active calibrator on the same car
   and date, and the e-mail of an active internal user (the notification needs a CreateUserId).
   --------------------------------------------------------------------------------------------- */
DECLARE @WorkPlanId INT, @OrderNumber NCHAR(12), @CarId INT, @Date DATE, @Email NVARCHAR(100);

SELECT TOP 1
    @WorkPlanId  = cto.OrderWorkPlanId,
    @OrderNumber = wp.OrderNumber,
    @CarId       = cto.CarId,
    @Date        = CAST(cto.AssignDate AS DATE)
FROM dbo.CarsToOrder AS cto
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = cto.OrderWorkPlanId AND wp.IsCancelled = 0
WHERE cto.IsDeleted = 0
  /* The procedures match dates exactly, so a row with a time part would never be touched and
     the injected CHECK would never fire. None exists today; keep it that way for the fixture. */
  AND cto.AssignDate = CAST(cto.AssignDate AS DATE)
  AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca
              WHERE ca.OrderWorkPlanId = cto.OrderWorkPlanId AND ca.CarId = cto.CarId
                AND ca.AssigmentDate = cto.AssignDate AND ca.IsDeleted = 0)
ORDER BY cto.AssignDate DESC;

SELECT TOP 1 @Email = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.GetSourceFilterByEmail(u.Email) AS f WHERE f.UserId IS NOT NULL)
ORDER BY u.ID;

IF @WorkPlanId IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'a car-day with its calibrator, and a user', N'none found', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

/* A date the order has no live car, calibrator or equipment row on, for the "new day" assign.
   On a date that has one, AssignCarToOrder takes its UPDATE branch or skips the calibrator
   copy, and cases 2 and 3 would measure the wrong thing. */
DECLARE @NewDate DATE = DATEADD(DAY, 400, @Date), @Tries INT = 0;
WHILE @Tries <= 50 AND (
       EXISTS (SELECT 1 FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @WorkPlanId AND AssignDate = @NewDate AND IsDeleted = 0)
    OR EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @WorkPlanId AND AssigmentDate = @NewDate AND IsDeleted = 0)
    OR EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @WorkPlanId AND AssigmentDate = @NewDate AND IsDeleted = 0))
BEGIN
    SET @NewDate = DATEADD(DAY, 1, @NewDate);
    SET @Tries += 1;
END;

IF @Tries > 50
BEGIN
    INSERT @Out VALUES (N'fixtures', N'a free date for the new-day cases', N'none in 50 days', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @ErrNo INT, @CarLive INT, @CalLive INT, @Rows INT, @TranAfter INT;

/* ---------------------------------------------------------------------------------------------
   1. RemoveCarAssignment, failure in the middle: the CarsToOrder soft delete is refused.
      Expected: the error reaches the caller, and the calibrator row deleted just before it is
      deleted no longer (the whole removal rolled back).
   --------------------------------------------------------------------------------------------- */
SET @Err = NULL; SET @ErrNo = NULL;
BEGIN TRANSACTION;
    ALTER TABLE dbo.CarsToOrder WITH NOCHECK ADD CONSTRAINT CK_Test_MBA1046_NoDelete CHECK (IsDeleted = 0);
    BEGIN TRY
        EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @WorkPlanId, @AssigmentDate = @Date, @CarId = @CarId, @LoggedInUserEmail = @Email;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
    END CATCH;
    SET @TranAfter = @@TRANCOUNT;
    SELECT @CalLive = COUNT(*) FROM dbo.CalibratorsToWorkPlan
    WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND CAST(AssigmentDate AS DATE) = @Date AND IsDeleted = 0;
IF @@TRANCOUNT > 0 ROLLBACK;

INSERT @Out VALUES (N'1a remove, refused mid-way: caller gets the error', N'error 547 (the CHECK)',
                    CONCAT(@ErrNo, N' ', ISNULL(LEFT(@Err, 160), N'no error')), IIF(@ErrNo = 547, N'PASS', N'FAIL'));
INSERT @Out VALUES (N'1b remove, refused mid-way: calibrator still assigned', N'> 0 live calibrator rows',
                    CONCAT(@CalLive, N' live (trancount after call ', @TranAfter, N')'), IIF(@CalLive > 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   2. AssignCarToOrder, failure inside the transaction: copying the calibrator onto the new day
      is refused. Expected: the error reaches the caller, and no car row exists on the new day.
   --------------------------------------------------------------------------------------------- */
SET @Err = NULL; SET @ErrNo = NULL;
BEGIN TRANSACTION;
    ALTER TABLE dbo.CalibratorsToWorkPlan WITH NOCHECK ADD CONSTRAINT CK_Test_MBA1046_NoCalibrator CHECK (CalibratorId < 0);
    BEGIN TRY
        EXEC dbo.AssignCarToOrder @CarID = @CarId, @OrderNumber = @OrderNumber, @Date = @NewDate, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
    END CATCH;
    SET @TranAfter = @@TRANCOUNT;
    SELECT @CarLive = COUNT(*) FROM dbo.CarsToOrder
    WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND CAST(AssignDate AS DATE) = @NewDate AND IsDeleted = 0;
IF @@TRANCOUNT > 0 ROLLBACK;

/* 547 only: a silent rollback inside the harness's own transaction surfaces as 266
   (transaction count mismatch), which is the harness talking, not the procedure. */
INSERT @Out VALUES (N'2a assign, refused inside the transaction: caller gets the error', N'error 547 (the CHECK)',
                    CONCAT(@ErrNo, N' ', ISNULL(LEFT(@Err, 160), N'no error (silent rollback)')), IIF(@ErrNo = 547, N'PASS', N'FAIL'));
INSERT @Out VALUES (N'2b assign, refused inside the transaction: no car row on the new day', N'0',
                    CONCAT(@CarLive, N' (trancount after call ', @TranAfter, N')'), IIF(@CarLive = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   3. Happy paths still work: assign on a new day, then remove it again.
   --------------------------------------------------------------------------------------------- */
SET @Err = NULL; SET @ErrNo = NULL;
BEGIN TRANSACTION;
    BEGIN TRY
        EXEC dbo.AssignCarToOrder @CarID = @CarId, @OrderNumber = @OrderNumber, @Date = @NewDate, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
        SELECT @CarLive = COUNT(*) FROM dbo.CarsToOrder
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND CAST(AssignDate AS DATE) = @NewDate AND IsDeleted = 0;
        SELECT @CalLive = COUNT(*) FROM dbo.CalibratorsToWorkPlan
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND CAST(AssigmentDate AS DATE) = @NewDate AND IsDeleted = 0;

        EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @WorkPlanId, @AssigmentDate = @NewDate, @CarId = @CarId, @LoggedInUserEmail = @Email;
        SELECT @Rows = COUNT(*) FROM dbo.CarsToOrder
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND CAST(AssignDate AS DATE) = @NewDate AND IsDeleted = 0;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
    END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;

INSERT @Out VALUES (N'3a assign on a new day succeeds with car and calibrator', N'no error, 1 car, > 0 calibrators',
                    CONCAT(ISNULL(LEFT(@Err, 120), N'no error'), N', ', @CarLive, N' car, ', @CalLive, N' calibrators'),
                    IIF(@Err IS NULL AND @CarLive = 1 AND @CalLive > 0, N'PASS', N'FAIL'));
INSERT @Out VALUES (N'3b removing that day succeeds', N'0 live car rows', CONCAT(@Rows, N' live'),
                    IIF(@Err IS NULL AND @Rows = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   4. Removing the same day twice notifies each calibrator once, and leaves rows deleted earlier
      untouched. Before MBA-1046 every removal re-notified calibrators removed earlier.
   --------------------------------------------------------------------------------------------- */
DECLARE @Before INT, @AfterFirst INT, @AfterSecond INT, @LiveCals INT, @Restamped INT;
SET @Err = NULL;
BEGIN TRANSACTION;
    BEGIN TRY
        SELECT @LiveCals = COUNT(*) FROM dbo.CalibratorsToWorkPlan
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND AssigmentDate = @Date AND IsDeleted = 0;
        SELECT @Before = COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @WorkPlanId;

        EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @WorkPlanId, @AssigmentDate = @Date, @CarId = @CarId, @LoggedInUserEmail = @Email;
        SELECT @AfterFirst = COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @WorkPlanId;

        /* Mark the first removal, so the second can be seen re-stamping it. */
        UPDATE dbo.CarsToOrder SET UpdatedDate = '2000-01-01'
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND AssignDate = @Date AND IsDeleted = 1;

        EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @WorkPlanId, @AssigmentDate = @Date, @CarId = @CarId, @LoggedInUserEmail = @Email;
        SELECT @AfterSecond = COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @WorkPlanId;
        SELECT @Restamped = COUNT(*) FROM dbo.CarsToOrder
        WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND AssignDate = @Date AND IsDeleted = 1 AND UpdatedDate <> '2000-01-01';
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
    END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;

INSERT @Out VALUES (N'4a first removal notifies each live calibrator once', CONCAT(@LiveCals, N' new'),
                    CONCAT(ISNULL(LEFT(@Err, 120) + N', ', N''), @AfterFirst - @Before, N' new'),
                    IIF(@Err IS NULL AND @AfterFirst - @Before = @LiveCals, N'PASS', N'FAIL'));
INSERT @Out VALUES (N'4b second removal sends nothing and re-stamps nothing', N'0 new, 0 re-stamped',
                    CONCAT(@AfterSecond - @AfterFirst, N' new, ', @Restamped, N' re-stamped'),
                    IIF(@Err IS NULL AND @AfterSecond = @AfterFirst AND @Restamped = 0, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
