/*
    Tests for dbo.AssignCalibratorsToOrder @ReplaceCalibrators                          MBA-1081
    ---------------------------------------------------------------------------------------------
    Unticking a calibrator in the assignment dialog and saving removed nothing: the procedure only
    ever added. @ReplaceCalibrators = 1 makes the list an exact set (decisions in Jira MBA-1081,
    comment 38703):
      - a car call: the car-day's exact set; a calibrator unticked on their LAST live row on the
        order goes back to no car (as RemoveCarAssignment does), otherwise the row is soft-deleted;
      - the no-car call: the order's exact set of no-car calibrators, any date;
      - only people whose row was deleted are told "You've been unassigned"; not someone put
        back on no car, nor someone still on a car that day (or anywhere, for the no-car call);
      - a car-day the call emptied is KEPT, with nobody on it (MBA-1046 decision 2026-12-15,
        Jira 39001, replacing the PR #103 retire rule); a row put back on no car has no date, and
        a later AssignCarToOrder on that existing car-day does not bring anyone back;
      - an inactive calibrator already in the set can be kept, not added.
    The default (0) stays add-only.

    Uses an active order with no live calibrator rows, three active users not on it, two cars and
    two 2030 dates, inside a transaction that is rolled back, so the file leaves the database as
    it found it. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedure sets its own; the harness must survive its THROW */

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-AssignCalibratorsToOrderReplace writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

DECLARE @Wp INT, @Order NCHAR(12), @Car1 INT, @Car2 INT, @A INT, @B INT, @C INT, @Dev INT, @Pre INT, @Email NVARCHAR(100);
DECLARE @D1 DATE = '2030-07-01', @D2 DATE = '2030-07-02', @D3 DATE = '2030-07-03';

/* An active order with no live calibrator row and no car on the test days, so only the test's
   own rows are on it. */
SELECT TOP 1 @Wp = wp.OrderWorkPlanId, @Order = wp.OrderNumber
FROM dbo.OrderWorkPlans AS wp
WHERE wp.IsCancelled = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.OrderWorkPlanId = wp.OrderWorkPlanId AND ca.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS c WHERE c.OrderWorkPlanId = wp.OrderWorkPlanId AND c.AssignDate IN (@D1, @D2, @D3) AND c.IsDeleted = 0)
ORDER BY wp.OrderWorkPlanId DESC;

/* A device with no row on that order. */
SELECT TOP 1 @Dev = md.ID FROM dbo.MeasurementDevices AS md
WHERE NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS x WHERE x.OrderWorkPlanId = @Wp AND x.MeasurementDeviceId = md.ID)
ORDER BY md.ID DESC;

SELECT TOP 1 @Car1 = c.CarId FROM dbo.Cars AS c ORDER BY c.CarId;
SELECT TOP 1 @Car2 = c.CarId FROM dbo.Cars AS c WHERE c.CarId <> @Car1 ORDER BY c.CarId;

/* Three active users (the procedure's own check) and an internal user to act as. */
DECLARE @Users TABLE (Seq INT IDENTITY, Id INT);
INSERT @Users (Id) SELECT TOP 3 u.ID FROM dbo.Users AS u WHERE u.IsActive = 1 AND u.ID > 0 ORDER BY u.ID DESC;
SELECT @A = Id FROM @Users WHERE Seq = 1;
SELECT @B = Id FROM @Users WHERE Seq = 2;
SELECT @C = Id FROM @Users WHERE Seq = 3;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.ID > 0 AND u.Email LIKE N'%@%' AND f.UserId = u.ID
ORDER BY u.ID;

IF @Wp IS NULL OR @Car2 IS NULL OR @C IS NULL OR @Dev IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an order with no calibrator, two cars, three users, a device', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @ErrNo INT, @Sa NVARCHAR(200), @Sb NVARCHAR(200), @Sc NVARCHAR(200);
DECLARE @Ids NVARCHAR(40);
DECLARE @CancelType INT = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'CancelOrderNotification');

/* A calibrator's live rows on the order as "car1@D1;nocar", sorted; '-' when none. */
DECLARE @StateOf NVARCHAR(MAX) = N'SELECT @s = ISNULL((SELECT STRING_AGG(x.r, N'';'') WITHIN GROUP (ORDER BY x.r) FROM (
        SELECT CASE WHEN ca.CarId IS NULL THEN N''nocar''
                    ELSE CONCAT(CASE ca.CarId WHEN @c1 THEN N''car1'' WHEN @c2 THEN N''car2'' ELSE N''car?'' END, N''@'',
                                CASE CAST(ca.AssigmentDate AS DATE) WHEN @d1 THEN N''D1'' WHEN @d2 THEN N''D2'' ELSE N''D?'' END) END AS r
        FROM dbo.CalibratorsToWorkPlan AS ca
        WHERE ca.OrderWorkPlanId = @w AND ca.CalibratorId = @cal AND ca.IsDeleted = 0) AS x), N''-'')';
DECLARE @StateParams NVARCHAR(200) = N'@s NVARCHAR(200) OUTPUT, @w INT, @cal INT, @c1 INT, @c2 INT, @d1 DATE, @d2 DATE';

/* Notifications on the order for one calibrator: "You've been unassigned" ones, and all of them. */
DECLARE @Unassigned NVARCHAR(MAX) = N'SELECT @n = COUNT(*) FROM dbo.CalibratorNotifications
    WHERE OrderWorkPlanId = @w AND CalibratorId = @cal AND NotificationTypeId = @t';
DECLARE @AllNotes NVARCHAR(MAX) = N'SELECT @n = COUNT(*) FROM dbo.CalibratorNotifications
    WHERE OrderWorkPlanId = @w AND CalibratorId IN (@a, @b, @c)';
DECLARE @Na0 INT, @Na1 INT, @Nb0 INT, @Nb1 INT, @Nc0 INT, @Nc1 INT, @All0 INT, @All1 INT;

BEGIN TRANSACTION;
BEGIN TRY
    /* 1. Default stays add-only: A and B on car1 D1, then a call with A only leaves B there. */
    SET @Ids = CONCAT(@A, N',', @B);
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email;
    SET @Ids = CAST(@A AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'1 default: a car call without B leaves B on the car-day', N'car1@D1', @Sb, IIF(@Sb = N'car1@D1', N'PASS', N'FAIL'));

    /* 2. Replace: B unticked on their only row goes back to no car; still on the order, so
          nobody is notified (rule 7). */
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na0 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb0 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na1 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb1 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    INSERT @Out VALUES (N'2 replace: B unticked on their last row goes back to no car, A stays', N'A car1@D1, B nocar',
        CONCAT(N'A ', @Sa, N', B ', @Sb), IIF(@Sa = N'car1@D1' AND @Sb = N'nocar', N'PASS', N'FAIL'));
    INSERT @Out VALUES (N'3 replace: B only put back on no car is not told "unassigned", nor A', N'A +0, B +0',
        CONCAT(N'A +', @Na1 - @Na0, N', B +', @Nb1 - @Nb0), IIF(@Na1 = @Na0 AND @Nb1 = @Nb0, N'PASS', N'FAIL'));

    /* 4. The same save again changes nothing and notifies nobody. */
    EXEC sys.sp_executesql @AllNotes, N'@n INT OUTPUT, @w INT, @a INT, @b INT, @c INT', @n = @All0 OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    SET @Ids = CAST(@B AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @AllNotes, N'@n INT OUTPUT, @w INT, @a INT, @b INT, @c INT', @n = @All1 OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'4 the same save twice (car + no-car) changes and notifies nothing', N'A car1@D1, B nocar, +0 notifications',
        CONCAT(N'A ', @Sa, N', B ', @Sb, N', +', @All1 - @All0, N' notifications'),
        IIF(@Sa = N'car1@D1' AND @Sb = N'nocar' AND @All1 = @All0, N'PASS', N'FAIL'));

    /* 5. The no-car call with an empty list takes B off the order; A's car row is not touched. */
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb0 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D2, @CalibratorIDs = N'', @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb1 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    INSERT @Out VALUES (N'5 empty no-car list (another date) removes B from the order, keeps A on the car', N'A car1@D1, B -, B +1',
        CONCAT(N'A ', @Sa, N', B ', @Sb, N', B +', @Nb1 - @Nb0),
        IIF(@Sa = N'car1@D1' AND @Sb = N'-' AND @Nb1 = @Nb0 + 1, N'PASS', N'FAIL'));

    /* 6. Unticked on a car-day while on another one: that row is deleted, not put on no car. */
    SET @Ids = CAST(@A AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D2, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na0 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na1 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'6 unticked on car1 D1 while also on car2 D2: car1 row deleted, A told once', N'car2@D2, +1',
        CONCAT(@Sa, N', +', @Na1 - @Na0), IIF(@Sa = N'car2@D2' AND @Na1 = @Na0 + 1, N'PASS', N'FAIL'));

    /* 7. Moved between cars on one date, the new car's call first: one row, on the new car. */
    SET @Ids = CAST(@B AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb0 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nb1 OUTPUT, @w = @Wp, @cal = @B, @t = @CancelType;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'7 moved car1 -> car2 on D1, car2 call first: one row, not told "unassigned"', N'car2@D1, +0',
        CONCAT(@Sb, N', +', @Nb1 - @Nb0), IIF(@Sb = N'car2@D1' AND @Nb1 = @Nb0, N'PASS', N'FAIL'));

    /* 8. ...and the old car's call first: back on no car, then the new car adopts that row. */
    /*    C is only put back on no car in between, so is not told "unassigned" (rule 7). */
    SET @Ids = CAST(@C AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nc0 OUTPUT, @w = @Wp, @cal = @C, @t = @CancelType;
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    SET @Ids = CONCAT(@B, N', ', @C);   /* spaces are allowed */
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sc OUTPUT, @w = @Wp, @cal = @C, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nc1 OUTPUT, @w = @Wp, @cal = @C, @t = @CancelType;
    INSERT @Out VALUES (N'8 moved car1 -> car2 on D1, car1 call first (B stays): C not told', N'B car2@D1, C car2@D1, C +0',
        CONCAT(N'B ', @Sb, N', C ', @Sc, N', C +', @Nc1 - @Nc0), IIF(@Sb = N'car2@D1' AND @Sc = N'car2@D1' AND @Nc1 = @Nc0, N'PASS', N'FAIL'));

    /* 9. Moved from a car to no car, the car call first and the no-car call after (decision 3). */
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nc0 OUTPUT, @w = @Wp, @cal = @C, @t = @CancelType;
    SET @Ids = CAST(@B AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    SET @Ids = CAST(@C AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sc OUTPUT, @w = @Wp, @cal = @C, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Nc1 OUTPUT, @w = @Wp, @cal = @C, @t = @CancelType;
    INSERT @Out VALUES (N'9 moved car2 -> no car: on no car, not told (still on the order)', N'nocar, +0',
        CONCAT(@Sc, N', +', @Nc1 - @Nc0), IIF(@Sc = N'nocar' AND @Nc1 = @Nc0, N'PASS', N'FAIL'));

    /* Now: A car2@D2, B car2@D1, C nocar. */

    /* 15. Emptying a car-day KEEPS it (MBA-1046, 2026-12-15): car row and device stay, the
           calibrator on their last row goes back on no car with no date. */
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D3, @QuartersOfDay = N'0', @LoggedInUserEmail = @Email;
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, CreatedByUserId, AssigmentDate, CarId)
    VALUES (@Wp, @Dev, 0, @D3, @Car1);
    /* AssignCarToOrder adopted C's no-car row onto car1 D3. */
    SET @Pre = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId = @C
                AND CarId = @Car1 AND AssigmentDate = @D3 AND IsDeleted = 0);
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D3, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sc OUTPUT, @w = @Wp, @cal = @C, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    DECLARE @CarRows INT = (SELECT COUNT(*) FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND CarId = @Car1 AND AssignDate = @D3 AND IsDeleted = 0);
    DECLARE @DevState NVARCHAR(200) = ISNULL((SELECT STRING_AGG(IIF(CarId IS NULL, N'nocar', N'car'), N';') FROM dbo.MeasurementDevicesToOrderHeaders
                                              WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @Dev AND IsDeleted = 0), N'-');
    DECLARE @CDated INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId = @C
                           AND CarId IS NULL AND AssigmentDate IS NOT NULL AND IsDeleted = 0);
    INSERT @Out VALUES (N'15 emptying a car-day keeps it: car row and device stay, calibrator on no car with no date',
        N'C 1 on car1@D3 -> nocar, 1 car row, device car, 0 dated no-car rows',
        CONCAT(N'C ', @Pre, N' on car1@D3 -> ', @Sc, N', ', @CarRows, N' car row, device ', @DevState, N', ', @CDated, N' dated no-car rows'),
        IIF(@Pre = 1 AND @Sc = N'nocar' AND @CarRows = 1 AND @DevState = N'car' AND @CDated = 0, N'PASS', N'FAIL'));

    /* 15b. Changing the kept car-day's hours does not bring C back (AssignCarToOrder only fills a
            car-day it creates). */
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D3, @QuartersOfDay = N'2,3', @LoggedInUserEmail = @Email, @ReplaceQuarters = 1;
    DECLARE @OnKept INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CarId = @Car1
                           AND AssigmentDate = @D3 AND IsDeleted = 0);
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sc OUTPUT, @w = @Wp, @cal = @C, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'15b editing the hours of the emptied car-day refills nobody', N'0 calibrators on car1@D3, C nocar',
        CONCAT(@OnKept, N' calibrators on car1@D3, C ', @Sc), IIF(@OnKept = 0 AND @Sc = N'nocar', N'PASS', N'FAIL'));
    /* Leave car1@D3 as the later cases expect: gone. */
    EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @Wp, @AssigmentDate = @D3, @CarId = @Car1, @LoggedInUserEmail = @Email;

    /* 16. A car-day that already had nobody is left alone by a save that removes nobody from it. */
    INSERT dbo.CarsToOrder (CarId, OrderWorkPlanId, AssignDate, AssignQuater0, UpdateUserID) VALUES (@Car2, @Wp, @D3, 1, 0);
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D3, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    SET @CarRows = (SELECT COUNT(*) FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND CarId = @Car2 AND AssignDate = @D3 AND IsDeleted = 0);
    INSERT @Out VALUES (N'16 an already empty car-day is not retired by a save that removed nobody', N'1 car row', CONCAT(@CarRows, N' car row'),
        IIF(@CarRows = 1, N'PASS', N'FAIL'));

    /* 17. A legacy no-car row next to a car row: the no-car call drops it without telling A
           "unassigned", since A is still on the order by car. */
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId) VALUES (@Wp, @A, @D1, 0, NULL);
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na0 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    SET @Ids = CAST(@C AS NVARCHAR(10));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    EXEC sys.sp_executesql @Unassigned, N'@n INT OUTPUT, @w INT, @cal INT, @t INT', @n = @Na1 OUTPUT, @w = @Wp, @cal = @A, @t = @CancelType;
    EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    INSERT @Out VALUES (N'17 legacy no-car row next to a car row: dropped, not notified', N'car2@D2, +0',
        CONCAT(@Sa, N', +', @Na1 - @Na0), IIF(@Sa = N'car2@D2' AND @Na1 = @Na0, N'PASS', N'FAIL'));

    /* 18. B deactivated since being put on car2 D1: saving that car-day with B kept still works. */
    UPDATE dbo.Users SET IsActive = 0 WHERE ID = @B;
    SET @Ids = CONCAT(@B, N',', @A);
    SET @Err = NULL;
    BEGIN TRY
        EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car2, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    END TRY
    BEGIN CATCH
        SET @Err = CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
    END CATCH;
    IF @Err IS NULL
    BEGIN
        EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sa OUTPUT, @w = @Wp, @cal = @A, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
        EXEC sys.sp_executesql @StateOf, @StateParams, @s = @Sb OUTPUT, @w = @Wp, @cal = @B, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2;
    END;
    INSERT @Out VALUES (N'18 an inactive calibrator already on the car-day can be kept', N'no error, A car2@D1;car2@D2, B car2@D1',
        ISNULL(LEFT(@Err, 200), CONCAT(N'no error, A ', @Sa, N', B ', @Sb)),
        IIF(@Err IS NULL AND @Sa = N'car2@D1;car2@D2' AND @Sb = N'car2@D1', N'PASS', N'FAIL'));
    SET @Err = NULL;
END TRY
BEGIN CATCH
    SET @Err = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE(), N' (line ', ERROR_LINE(), N')'), 400);
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
IF @Err IS NOT NULL INSERT @Out VALUES (N'run', N'no error', @Err, N'FAIL');

/* 10-14. Refused in replace mode (each before anything is written; the procedure's XACT_ABORT also
          rolls back this harness transaction, so nothing is read afterwards). */
DECLARE @Bad TABLE (Seq INT IDENTITY, List NVARCHAR(40), CarId INT, Dt DATE, Label NVARCHAR(80));
INSERT @Bad (List, CarId, Dt, Label) VALUES
    (CONCAT(@A, N',,', @B), @Car1, @D1, N'10 replace refuses an empty piece'),
    (CONCAT(@A, N','),      @Car1, @D1, N'11 replace refuses a trailing comma'),
    (CONCAT(N',', @A),      NULL,  @D1, N'12 replace refuses a leading comma (no-car call)'),
    (N'12a',                @Car1, @D1, N'13 replace refuses a non-number'),
    (CAST(@A AS NVARCHAR(10)), @Car1, NULL, N'14 replace refuses a car call with no date');
DECLARE @i INT = 1, @List NVARCHAR(40), @BadCar INT, @BadDate DATE, @Label NVARCHAR(80);
WHILE @i <= 5
BEGIN
    SELECT @List = List, @BadCar = CarId, @BadDate = Dt, @Label = Label FROM @Bad WHERE Seq = @i;
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRANSACTION;
        BEGIN TRY
            EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @BadDate, @CalibratorIDs = @List, @Note = NULL, @CarId = @BadCar, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
        END TRY
        BEGIN CATCH
            SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
        END CATCH;
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (@Label, N'51000', CONCAT(ISNULL(CAST(@ErrNo AS NVARCHAR(10)), N'no error'), N' ', LEFT(@Err, 80)),
        IIF(@ErrNo = 51000, N'PASS', N'FAIL'));
    SET @i += 1;
END;

/* 19. ...but adding an inactive calibrator to a set they are not in is still refused. */
SET @Err = NULL; SET @ErrNo = NULL;
BEGIN TRANSACTION;
    BEGIN TRY
        UPDATE dbo.Users SET IsActive = 0 WHERE ID = @B;
        SET @Ids = CAST(@B AS NVARCHAR(10));
        EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = @Ids, @Note = NULL, @CarId = @Car1, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE(); SET @ErrNo = ERROR_NUMBER();
    END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'19 adding an inactive calibrator is still refused in replace mode', N'51000 Incorrect or inactive...',
    CONCAT(ISNULL(CAST(@ErrNo AS NVARCHAR(10)), N'no error'), N' ', LEFT(@Err, 60)),
    IIF(@ErrNo = 51000 AND @Err LIKE N'Incorrect or inactive%', N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
