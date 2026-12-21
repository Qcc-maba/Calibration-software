/*
    Tests for dbo.AssignEquipmentToOrder, one car-day at a time                       MBA-1111
    ---------------------------------------------------------------------------------------------
    Every save used to soft-delete the order's whole equipment set and re-insert the list on one
    car and date, so editing one day of a multi-day order wiped every other day. Now:
      - a car call is that car-day's exact set; other days and cars are untouched;
      - the no-car call is the order's exact set of no-car devices, with no date, and ignores a
        device already on one of the order's car-days;
      - a device added to a car-day leaves the no-car set;
      - a car call for a date the car is not on the order writes nothing and raises nothing;
      - an added device must be Available; one already in the set is kept whatever its status;
      - a car call with no date, a garbled list ('0', too big, empty piece) and an unknown order
        are refused;
      - a new car-day still starts with the equipment of the order's earliest day
        (dbo.AssignCarToOrder; ticket criterion 1).

    An active order with no live equipment, calibrator or car rows, two cars, four Available
    devices and one that is not, on 2030 dates. Part 1 runs in one transaction that is rolled
    back. Each refusal in part 2 runs in its own transaction with its own fixtures, because the
    procedure's XACT_ABORT rolls back the harness transaction when it throws. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedure sets its own; the harness must survive its THROW */

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-AssignEquipmentPerCarDay writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(200), Actual NVARCHAR(400), Result NVARCHAR(20));

DECLARE @Wp INT, @Order NCHAR(12), @Car1 INT, @Car2 INT, @A INT, @B INT, @C INT, @E INT, @X INT, @Email NVARCHAR(100);
DECLARE @D1 DATE = '2030-09-02', @D2 DATE = '2030-09-03', @D3 DATE = '2030-09-04', @D4 DATE = '2030-09-05';

SELECT TOP 1 @Wp = wp.OrderWorkPlanId, @Order = wp.OrderNumber
FROM dbo.OrderWorkPlans AS wp
WHERE wp.IsCancelled = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS md WHERE md.OrderWorkPlanId = wp.OrderWorkPlanId AND md.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.OrderWorkPlanId = wp.OrderWorkPlanId AND ca.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS c WHERE c.OrderWorkPlanId = wp.OrderWorkPlanId AND c.IsDeleted = 0)
ORDER BY wp.OrderWorkPlanId DESC;

SELECT TOP 1 @Car1 = c.CarId FROM dbo.Cars AS c
WHERE NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS x WHERE x.CarId = c.CarId AND x.AssignDate BETWEEN @D1 AND @D4 AND x.IsDeleted = 0)
ORDER BY c.CarId;
SELECT TOP 1 @Car2 = c.CarId FROM dbo.Cars AS c
WHERE c.CarId <> @Car1
  AND NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS x WHERE x.CarId = c.CarId AND x.AssignDate BETWEEN @D1 AND @D4 AND x.IsDeleted = 0)
ORDER BY c.CarId;

/* Devices by status name: status ids differ between STAGE and PROD. */
DECLARE @Avail TABLE (Seq INT IDENTITY, Id INT);
INSERT @Avail (Id)
SELECT TOP 4 md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG = N'Available'
WHERE md.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS x WHERE x.MeasurementDeviceId = md.ID AND x.AssigmentDate BETWEEN @D1 AND @D4 AND x.IsDeleted = 0)
ORDER BY md.ID;
SELECT @A = Id FROM @Avail WHERE Seq = 1;
SELECT @B = Id FROM @Avail WHERE Seq = 2;
SELECT @C = Id FROM @Avail WHERE Seq = 3;
SELECT @E = Id FROM @Avail WHERE Seq = 4;

SELECT TOP 1 @X = md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG <> N'Available'
WHERE md.IsDeleted = 0
ORDER BY md.ID;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.ID > 0 AND u.Email LIKE N'%@%' AND f.UserId = u.ID
ORDER BY u.ID;

IF @Wp IS NULL OR @Car2 IS NULL OR @E IS NULL OR @X IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an empty order, two cars, four Available devices, one not, a user', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

/* The order's live equipment as "A@1D1;B@nocar", sorted; '-' when none. */
DECLARE @StateSql NVARCHAR(MAX) = N'SELECT @s = ISNULL((SELECT STRING_AGG(x.r, N'';'') WITHIN GROUP (ORDER BY x.r) FROM (
        SELECT CONCAT(CASE md.MeasurementDeviceId WHEN @a THEN N''A'' WHEN @b THEN N''B'' WHEN @c THEN N''C'' WHEN @e THEN N''E'' WHEN @x THEN N''X'' ELSE N''?'' END, N''@'',
               CASE WHEN md.CarId IS NULL THEN CONCAT(N''nocar'', IIF(md.AssigmentDate IS NULL, N'''', N''+date''))
                    ELSE CONCAT(CASE md.CarId WHEN @c1 THEN N''1'' WHEN @c2 THEN N''2'' ELSE N''?'' END,
                                CASE md.AssigmentDate WHEN @d1 THEN N''D1'' WHEN @d2 THEN N''D2'' WHEN @d3 THEN N''D3'' WHEN @d4 THEN N''D4'' ELSE N''D?'' END) END) AS r
        FROM dbo.MeasurementDevicesToOrderHeaders AS md
        WHERE md.OrderWorkPlanId = @w AND md.IsDeleted = 0) AS x), N''-'')';
DECLARE @StateParams NVARCHAR(300) = N'@s NVARCHAR(400) OUTPUT, @w INT, @a INT, @b INT, @c INT, @e INT, @x INT, @c1 INT, @c2 INT, @d1 DATE, @d2 DATE, @d3 DATE, @d4 DATE';

DECLARE @S NVARCHAR(400), @Err NVARCHAR(400), @ErrNo INT, @Keep INT, @KeepAfter INT, @Exp NVARCHAR(200), @Before NVARCHAR(400);
DECLARE @AB NVARCHAR(40) = CONCAT(@A, N',', @B), @AX NVARCHAR(40) = CONCAT(@A, N',', @X),
        @Al NVARCHAR(20) = CAST(@A AS NVARCHAR(20)), @Bl NVARCHAR(20) = CAST(@B AS NVARCHAR(20)),
        @Cl NVARCHAR(20) = CAST(@C AS NVARCHAR(20)), @Xl NVARCHAR(20) = CAST(@X AS NVARCHAR(20)),
        @El NVARCHAR(20) = CAST(@E AS NVARCHAR(20));

/* ---------------------------------------------------------------- part 1: one transaction */
BEGIN TRANSACTION;
BEGIN TRY
    /* Car1 on D1 and D2, car2 on D2. */
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D2, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
    EXEC dbo.AssignCarToOrder @CarID = @Car2, @OrderNumber = @Order, @Date = @D2, @QuartersOfDay = N'2',   @LoggedInUserEmail = @Email;

    /* 1: the multi-day default - the dialog saves the same set on each day. */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Cl, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car2;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2;C@2D2';
    INSERT @Out VALUES (N'1 each day keeps its own save (the old proc kept only the last)', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 2: edit one day only: D1 becomes {B, C}. A unticked, C added, B kept as the same row. */
    SELECT @Keep = MeasurementDevicesToOrderHeadersId FROM dbo.MeasurementDevicesToOrderHeaders
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @B AND CarId = @Car1 AND AssigmentDate = @D1 AND IsDeleted = 0;
    DECLARE @BC NVARCHAR(40) = CONCAT(@B, N',', @C);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @BC, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1;C@2D2';
    INSERT @Out VALUES (N'2 editing D1 leaves D2 and the other car alone', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));
    SELECT @KeepAfter = MeasurementDevicesToOrderHeadersId FROM dbo.MeasurementDevicesToOrderHeaders
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @B AND CarId = @Car1 AND AssigmentDate = @D1 AND IsDeleted = 0;
    INSERT @Out VALUES (N'2b a device kept on the day keeps its row', CAST(@Keep AS NVARCHAR(20)), CAST(@KeepAfter AS NVARCHAR(20)), IIF(@Keep = @KeepAfter, N'PASS', N'FAIL'));

    /* 3: an empty list empties that car-day only. */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = N'', @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car2;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1';
    INSERT @Out VALUES (N'3 an empty list clears that car-day only', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 4: the no-car call is the no-car set, with no date, and leaves car-days alone. E is on
          none of the order's car-days (A, B and C all are by now), so the no-car set takes it. */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @El, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = NULL;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @El, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = 0;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1;E@nocar';
    INSERT @Out VALUES (N'4 no car (NULL or 0, any date): one dateless row, car-days untouched', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 4b: C is listed too, but C is on car1 D1: the no-car set does not take it. */
    DECLARE @EC NVARCHAR(40) = CONCAT(@E, N',', @C);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @EC, @CheckDate = NULL, @LoggedInUserEmail = @Email, @CarId = NULL;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    INSERT @Out VALUES (N'4b the no-car call ignores a device already on a car-day', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 4c: A has a stray no-car row next to its car-day row; a no-car call listing A drops it. */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @A, NULL, NULL, 0);
    DECLARE @AE NVARCHAR(40) = CONCAT(@A, N',', @E);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AE, @CheckDate = NULL, @LoggedInUserEmail = @Email, @CarId = NULL;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    INSERT @Out VALUES (N'4c a device on a car-day loses a stray no-car row', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 4d: a row on a car-day that no longer exists (car2 is not on the order on D3) does not
           count as "on a car": E stays in the no-car set. */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @E, @D3, @Car2, 0);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @El, @CheckDate = NULL, @LoggedInUserEmail = @Email, @CarId = NULL;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1;E@2D3;E@nocar';
    INSERT @Out VALUES (N'4d a row on a removed car-day does not keep a device off no car', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @E AND CarId = @Car2 AND AssigmentDate = @D3;

    /* 5: adding E to a car-day takes it off no car. */
    DECLARE @BCE NVARCHAR(40) = CONCAT(@B, N',', @C, N',', @E);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @BCE, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1;E@1D1';
    INSERT @Out VALUES (N'5 a device added to a car-day leaves the no-car set', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 6: unticking a device's LAST day removes it from the order (not back to no car). */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2';
    INSERT @Out VALUES (N'6 a device unticked on its last day leaves the order', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 7: duplicates of a kept device on the car-day are dropped. */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @A, @D2, @Car1, 0);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2';
    INSERT @Out VALUES (N'7 a duplicate row on the car-day is dropped', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 8: a device that is not Available but already on the day is kept (B unticked). */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @X, @D1, @Car1, 0);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AX, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D2;X@1D1';
    INSERT @Out VALUES (N'8 a device already on the day is kept whatever its status', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 9: a car that is not on the order that day: nothing written, no error (decision 2026-12-20). */
    SET @Before = @S;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Cl, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car2;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Cl, @CheckDate = @D3, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    INSERT @Out VALUES (N'9 a car not on the order that day: skipped, nothing written', @Before, @S, IIF(@S = @Before, N'PASS', N'FAIL'));
    SET @ErrNo = @@TRANCOUNT;
    INSERT @Out VALUES (N'9b the skip leaves the caller''s transaction open', N'1', CAST(@ErrNo AS NVARCHAR(10)), IIF(@ErrNo = 1, N'PASS', N'FAIL'));

    /* 10: ticket criterion 1 - a NEW car-day starts with the order's earliest day's equipment. */
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D4, @QuartersOfDay = N'0', @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;A@1D4;B@1D2;X@1D1;X@1D4';
    INSERT @Out VALUES (N'10 a new car-day copies the earliest day (AssignCarToOrder)', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'part 1 unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' line ', ERROR_LINE(), N': ', ERROR_MESSAGE()), N'FAIL');
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------- part 2: refusals
   Each in its own transaction with its own fixtures (car1 on D1 holding A), then the bad call.
   A refusal rolls that transaction back (the procedure's XACT_ABORT), so nothing is read after
   it; check 18 proves nothing was left behind. */
DECLARE @Bad TABLE (Seq INT IDENTITY, Ord NVARCHAR(100), List NVARCHAR(60), CarId INT, Dt DATE, ErrNo INT, Label NVARCHAR(100));
INSERT @Bad (Ord, List, CarId, Dt, ErrNo, Label) VALUES
    (@Order,        @AX,                                @Car1, @D1,  51000, N'11 adding a device that is not Available is refused'),
    (@Order,        @Bl,                                @Car1, NULL, 51000, N'12 a car call with no date is refused'),
    (@Order,        CONCAT(@A, N',,', @B),              @Car1, @D1,  51000, N'13 a list with an empty piece is refused'),
    (@Order,        CONCAT(@A, N',0'),                  @Car1, @D1,  51000, N'14 a 0 in the list is refused'),
    (@Order,        CONCAT(@A, N',99999999999'),        @Car1, @D1,  51000, N'15 a number too big for INT is refused'),
    (@Order,        CONCAT(@A, N',', NCHAR(178)),       @Car1, @D1,  51000, N'16 a superscript digit is refused'),
    (N'NO-SUCH-ORD', @Bl,                               @Car1, @D1,  51001, N'17 an unknown order is refused');
DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Bad), @BOrd NVARCHAR(100), @BList NVARCHAR(60), @BCar INT, @BDt DATE, @BErr INT, @Label NVARCHAR(100);
WHILE @i <= @n
BEGIN
    SELECT @BOrd = Ord, @BList = List, @BCar = CarId, @BDt = Dt, @BErr = ErrNo, @Label = Label FROM @Bad WHERE Seq = @i;
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRANSACTION;
    BEGIN TRY
        EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'0', @LoggedInUserEmail = @Email;
        EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Al, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
        EXEC dbo.AssignEquipmentToOrder @OrderID = @BOrd, @EquipmentIDs = @BList, @CheckDate = @BDt, @LoggedInUserEmail = @Email, @CarId = @BCar;
    END TRY
    BEGIN CATCH
        SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
    END CATCH;
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    INSERT @Out VALUES (@Label, CAST(@BErr AS NVARCHAR(10)),
        CONCAT(ISNULL(CAST(@ErrNo AS NVARCHAR(10)), N'no error'), N' ', LEFT(@Err, 80)),
        IIF(@ErrNo = @BErr, N'PASS', N'FAIL'));
    SET @i += 1;
END;

/* Nothing from parts 1 and 2 may survive. */
EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @e = @E, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
SET @n = (SELECT COUNT(*) FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0);
INSERT @Out VALUES (N'18 the test left nothing behind', N'- and 0 car-days', CONCAT(@S, N' and ', @n, N' car-days'), IIF(@S = N'-' AND @n = 0, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
