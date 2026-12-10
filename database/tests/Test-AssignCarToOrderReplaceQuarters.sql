/*
    Tests for dbo.AssignCarToOrder @ReplaceQuarters                                     MBA-1046
    ---------------------------------------------------------------------------------------------
    @ReplaceQuarters = 1 makes @QuartersOfDay the car-day's exact set, so the edit dialogs can drop
    a time slot in one call instead of removing the day and writing it again (which notified the
    calibrators "You've been unassigned" on every such edit). The default keeps the merge.

    Builds one car-day on a 2030 date of an active order, inside a transaction that is rolled back,
    so the file leaves the database as it found it. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedure sets its own; the harness must survive its THROW */

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-AssignCarToOrderReplaceQuarters writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

DECLARE @Wp INT, @Order NCHAR(12), @Car INT, @Cal INT, @Email NVARCHAR(100);
DECLARE @Day DATE = '2030-06-03', @NewDay DATE = '2030-06-04';

/* An active order with a live calibrator and no rows on the two test days. */
SELECT TOP 1 @Wp = wp.OrderWorkPlanId, @Order = wp.OrderNumber, @Cal = ca.CalibratorId
FROM dbo.OrderWorkPlans AS wp
JOIN dbo.CalibratorsToWorkPlan AS ca ON ca.OrderWorkPlanId = wp.OrderWorkPlanId AND ca.IsDeleted = 0
WHERE wp.IsCancelled = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS c WHERE c.OrderWorkPlanId = wp.OrderWorkPlanId AND c.AssignDate IN (@Day, @NewDay))
ORDER BY wp.OrderWorkPlanId DESC;

/* A car nobody uses on the test days, and an internal user. */
SELECT TOP 1 @Car = c.CarId FROM dbo.Cars AS c
WHERE NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS x WHERE x.CarId = c.CarId AND x.AssignDate IN (@Day, @NewDay) AND x.IsDeleted = 0)
ORDER BY c.CarId;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.ID > 0 AND u.Email LIKE N'%@%' AND f.UserId = u.ID
ORDER BY u.ID;

IF @Wp IS NULL OR @Car IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an order with a calibrator, a free car, a user', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @ErrNo INT, @Slots NVARCHAR(10), @Cals INT, @Notes INT;

/* The car-day's set slots as "0,1,...", or '-' when none. */
DECLARE @SlotsOf NVARCHAR(400) = N'SELECT @s = ISNULL(NULLIF(CONCAT_WS(N'','', IIF(AssignQuater0 = 1, N''0'', NULL), IIF(AssignQuater1 = 1, N''1'', NULL),
    IIF(AssignQuater2 = 1, N''2'', NULL), IIF(AssignQuater3 = 1, N''3'', NULL)), N''''), N''-'')
    FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @w AND CarId = @c AND AssignDate = @d AND IsDeleted = 0';

BEGIN TRANSACTION;
BEGIN TRY
    /* A full day, the default way. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = N'0,1,2,3', @LoggedInUserEmail = @Email;
    SELECT @Cals = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    SELECT @Notes = COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @Wp;

    /* 1. Default: passing one slot keeps the others (merge, unchanged). */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = N'1', @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @SlotsOf, N'@s NVARCHAR(10) OUTPUT, @w INT, @c INT, @d DATE', @s = @Slots OUTPUT, @w = @Wp, @c = @Car, @d = @Day;
    INSERT @Out VALUES (N'1 default still merges: passing 1 keeps 0,1,2,3', N'0,1,2,3', @Slots, IIF(@Slots = N'0,1,2,3', N'PASS', N'FAIL'));

    /* 2. Replace: the car-day ends with exactly the slots passed. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = N'1,3', @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
    EXEC sys.sp_executesql @SlotsOf, N'@s NVARCHAR(10) OUTPUT, @w INT, @c INT, @d DATE', @s = @Slots OUTPUT, @w = @Wp, @c = @Car, @d = @Day;
    INSERT @Out VALUES (N'2 replace drops the slots not passed', N'1,3', @Slots, IIF(@Slots = N'1,3', N'PASS', N'FAIL'));

    /* 3. ...in one call: one live car row, calibrators untouched. The notification count only
          guards against AssignCarToOrder starting to notify (it never has); the end of the false
          "You've been unassigned" comes from the app no longer calling RemoveCarAssignment, which
          is tested in the app repo, not here. */
    DECLARE @Rows INT = (SELECT COUNT(*) FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND CarId = @Car AND AssignDate = @Day AND IsDeleted = 0);
    DECLARE @Cals2 INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0);
    DECLARE @Notes2 INT = (SELECT COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @Wp);
    INSERT @Out VALUES (N'3 replace keeps the row and the calibrators (and does not start notifying)', N'1 row, 0 calibrator change, 0 notifications',
        CONCAT(@Rows, N' row, ', @Cals2 - @Cals, N' calibrator change, ', @Notes2 - @Notes, N' notifications'),
        IIF(@Rows = 1 AND @Cals2 = @Cals AND @Notes2 = @Notes, N'PASS', N'FAIL'));

    /* 10. Spaces in the list are fine. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = N'0, 2', @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
    EXEC sys.sp_executesql @SlotsOf, N'@s NVARCHAR(10) OUTPUT, @w INT, @c INT, @d DATE', @s = @Slots OUTPUT, @w = @Wp, @c = @Car, @d = @Day;
    INSERT @Out VALUES (N'10 replace accepts spaces in the list (''0, 2'')', N'0,2', @Slots, IIF(@Slots = N'0,2', N'PASS', N'FAIL'));

    /* 4. Replace on a car-day that does not exist yet writes exactly that set. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @NewDay, @QuartersOfDay = N'2', @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
    EXEC sys.sp_executesql @SlotsOf, N'@s NVARCHAR(10) OUTPUT, @w INT, @c INT, @d DATE', @s = @Slots OUTPUT, @w = @Wp, @c = @Car, @d = @NewDay;
    INSERT @Out VALUES (N'4 replace on a new car-day inserts that set', N'2', @Slots, IIF(@Slots = N'2', N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    SET @Err = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE(), N' (line ', ERROR_LINE(), N')'), 400);
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
IF @Err IS NOT NULL INSERT @Out VALUES (N'run', N'no error', @Err, N'FAIL');

/* 5. Replace with no slot is refused. The check runs before the procedure writes anything; its
      XACT_ABORT also rolls back this harness transaction, so the slots are not read afterwards. */
SET @Err = NULL; SET @ErrNo = NULL;
BEGIN TRANSACTION;
    BEGIN TRY
        EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = NULL, @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
    END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'5 replace with no slot is refused', N'51000 At least one time slot...',
    CONCAT(ISNULL(CAST(@ErrNo AS NVARCHAR(10)), N'no error'), N' ', LEFT(@Err, 60)),
    IIF(@ErrNo = 51000 AND @Err LIKE N'At least one time slot%', N'PASS', N'FAIL'));

/* 6-9. Replace with '' or an empty piece (each parses as slot 0), or a slot outside 0..3, is refused. */
DECLARE @Bad TABLE (Seq INT IDENTITY, List NVARCHAR(10), Label NVARCHAR(60));
INSERT @Bad (List, Label) VALUES (N'', N'6 replace with an empty string is refused'), (N'1,5', N'7 replace with a slot outside 0..3 is refused'),
    (N'1,,3', N'8 replace with an empty piece is refused'), (N'1,3,', N'9 replace with a trailing comma is refused');
DECLARE @i INT = 1, @List NVARCHAR(10), @Label NVARCHAR(60);
WHILE @i <= 4
BEGIN
    SELECT @List = List, @Label = Label FROM @Bad WHERE Seq = @i;
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRANSACTION;
        BEGIN TRY
            EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = @List, @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
        END TRY
        BEGIN CATCH
            SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
        END CATCH;
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (@Label, N'51000', CONCAT(ISNULL(CAST(@ErrNo AS NVARCHAR(10)), N'no error'), N' ', LEFT(@Err, 60)),
        IIF(@ErrNo = 51000, N'PASS', N'FAIL'));
    SET @i += 1;
END;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
