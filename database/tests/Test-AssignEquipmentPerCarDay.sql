/*
    Tests for dbo.AssignEquipmentToOrder, one car-day at a time                       MBA-1111
    ---------------------------------------------------------------------------------------------
    Every save used to soft-delete the order's whole equipment set and re-insert the list on one
    car and date, so editing one day of a multi-day order wiped every other day. Now:
      - a car call is that car-day's exact set; other days and cars are untouched;
      - the no-car call is the order's exact set of no-car devices, with no date;
      - a device added to a car-day leaves the no-car set;
      - a car call needs a date and a car that is on the order that day;
      - an added device must be Available; one already in the set is kept whatever its status;
      - a garbled list and an unknown order are refused;
      - a new car-day still starts with the equipment of the order's earliest day
        (dbo.AssignCarToOrder; ticket criterion 1).

    An active order with no live equipment or calibrator rows and no car on the test days, two
    cars, three Available devices and one that is not, on 2030 dates, inside a transaction that
    is rolled back. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedure sets its own; the harness must survive its THROW */

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-AssignEquipmentPerCarDay writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(200), Actual NVARCHAR(400), Result NVARCHAR(20));

DECLARE @Wp INT, @Order NCHAR(12), @Car1 INT, @Car2 INT, @A INT, @B INT, @C INT, @X INT, @Email NVARCHAR(100);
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
SELECT TOP 3 md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG = N'Available'
WHERE md.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS x WHERE x.MeasurementDeviceId = md.ID AND x.AssigmentDate BETWEEN @D1 AND @D4 AND x.IsDeleted = 0)
ORDER BY md.ID;
SELECT @A = Id FROM @Avail WHERE Seq = 1;
SELECT @B = Id FROM @Avail WHERE Seq = 2;
SELECT @C = Id FROM @Avail WHERE Seq = 3;

SELECT TOP 1 @X = md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG <> N'Available'
WHERE md.IsDeleted = 0
ORDER BY md.ID;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.ID > 0 AND u.Email LIKE N'%@%' AND f.UserId = u.ID
ORDER BY u.ID;

IF @Wp IS NULL OR @Car2 IS NULL OR @C IS NULL OR @X IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an empty order, two cars, three Available devices, one not, a user', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

/* The order's live equipment as "A@1D1;B@nocar", sorted; '-' when none. */
DECLARE @StateSql NVARCHAR(MAX) = N'SELECT @s = ISNULL((SELECT STRING_AGG(x.r, N'';'') WITHIN GROUP (ORDER BY x.r) FROM (
        SELECT CONCAT(CASE md.MeasurementDeviceId WHEN @a THEN N''A'' WHEN @b THEN N''B'' WHEN @c THEN N''C'' WHEN @x THEN N''X'' ELSE N''?'' END, N''@'',
               CASE WHEN md.CarId IS NULL THEN CONCAT(N''nocar'', IIF(md.AssigmentDate IS NULL, N'''', N''+date''))
                    ELSE CONCAT(CASE md.CarId WHEN @c1 THEN N''1'' WHEN @c2 THEN N''2'' ELSE N''?'' END,
                                CASE md.AssigmentDate WHEN @d1 THEN N''D1'' WHEN @d2 THEN N''D2'' WHEN @d3 THEN N''D3'' WHEN @d4 THEN N''D4'' ELSE N''D?'' END) END) AS r
        FROM dbo.MeasurementDevicesToOrderHeaders AS md
        WHERE md.OrderWorkPlanId = @w AND md.IsDeleted = 0) AS x), N''-'')';
DECLARE @StateParams NVARCHAR(300) = N'@s NVARCHAR(400) OUTPUT, @w INT, @a INT, @b INT, @c INT, @x INT, @c1 INT, @c2 INT, @d1 DATE, @d2 DATE, @d3 DATE, @d4 DATE';

DECLARE @S NVARCHAR(400), @Err NVARCHAR(400), @ErrNo INT, @Keep INT, @KeepAfter INT, @Exp NVARCHAR(200);
DECLARE @AB NVARCHAR(40) = CONCAT(@A, N',', @B), @Al NVARCHAR(20) = CAST(@A AS NVARCHAR(20)),
        @Bl NVARCHAR(20) = CAST(@B AS NVARCHAR(20)), @Cl NVARCHAR(20) = CAST(@C AS NVARCHAR(20));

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
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2;C@2D2';
    INSERT @Out VALUES (N'1 each day keeps its own save (the old proc kept only the last)', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 2: edit one day only: D1 becomes {B, C}. A unticked, C added, B kept as the same row. */
    SELECT @Keep = MeasurementDevicesToOrderHeadersId FROM dbo.MeasurementDevicesToOrderHeaders
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @B AND CarId = @Car1 AND AssigmentDate = @D1 AND IsDeleted = 0;
    DECLARE @BC NVARCHAR(40) = CONCAT(@B, N',', @C);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @BC, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1;C@2D2';
    INSERT @Out VALUES (N'2 editing D1 leaves D2 and the other car alone', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));
    SELECT @KeepAfter = MeasurementDevicesToOrderHeadersId FROM dbo.MeasurementDevicesToOrderHeaders
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @B AND CarId = @Car1 AND AssigmentDate = @D1 AND IsDeleted = 0;
    INSERT @Out VALUES (N'2b a device kept on the day keeps its row', CAST(@Keep AS NVARCHAR(20)), CAST(@KeepAfter AS NVARCHAR(20)), IIF(@Keep = @KeepAfter, N'PASS', N'FAIL'));

    /* 3: an empty list empties that car-day only. */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = N'', @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car2;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;B@1D1;B@1D2;C@1D1';
    INSERT @Out VALUES (N'3 an empty list clears that car-day only', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 4: the no-car call is the no-car set, with no date, and leaves car-days alone. */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Al, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = NULL;
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Al, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = 0;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D2;A@nocar;B@1D1;B@1D2;C@1D1';
    INSERT @Out VALUES (N'4 no car (NULL or 0, any date): one dateless row, car-days untouched', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 5: adding A to a car-day takes it off no car. */
    DECLARE @BCA NVARCHAR(40) = CONCAT(@B, N',', @C, N',', @A);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @BCA, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2;C@1D1';
    INSERT @Out VALUES (N'5 a device added to a car-day leaves the no-car set', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 6: unticking a device's LAST day removes it from the order (not back to no car). */
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2';
    INSERT @Out VALUES (N'6 a device unticked on its last day leaves the order', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 7: duplicates of a kept device on the car-day are dropped. */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @A, @D2, @Car1, 0);
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AB, @CheckDate = @D2, @LoggedInUserEmail = @Email, @CarId = @Car1;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D1;B@1D2';
    INSERT @Out VALUES (N'7 a duplicate row on the car-day is dropped', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));

    /* 8: a device not Available: refused when added, kept when already on the day. */
    DECLARE @AX NVARCHAR(40) = CONCAT(@A, N',', @X);
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY
        EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AX, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    END TRY
    BEGIN CATCH
        SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
    END CATCH;
    INSERT @Out VALUES (N'8a adding a device that is not Available is refused', N'51000', CONCAT(@ErrNo, N' ', @Err), IIF(@ErrNo = 51000, N'PASS', N'FAIL'));
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted)
    VALUES (@Wp, @X, @D1, @Car1, 0);
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY
        EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @AX, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1;
    END TRY
    BEGIN CATCH
        SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE();
    END CATCH;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;B@1D2;X@1D1';
    INSERT @Out VALUES (N'8b one already on the day is kept (B unticked)', @Exp, CONCAT(@S, IIF(@ErrNo IS NULL, N'', CONCAT(N' err ', @ErrNo, N' ', @Err))),
        IIF(@S = @Exp AND @ErrNo IS NULL, N'PASS', N'FAIL'));

    /* 9: refusals, and a refused call changes nothing. */
    DECLARE @Before NVARCHAR(400) = @S;
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Bl, @CheckDate = NULL, @LoggedInUserEmail = @Email, @CarId = @Car1; END TRY
    BEGIN CATCH SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE(); END CATCH;
    INSERT @Out VALUES (N'9a a car with no date is refused', N'51000', CONCAT(@ErrNo, N' ', @Err), IIF(@ErrNo = 51000, N'PASS', N'FAIL'));

    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Bl, @CheckDate = @D3, @LoggedInUserEmail = @Email, @CarId = @Car1; END TRY
    BEGIN CATCH SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE(); END CATCH;
    INSERT @Out VALUES (N'9b a car that is not on the order that day is refused', N'51000', CONCAT(@ErrNo, N' ', @Err), IIF(@ErrNo = 51000, N'PASS', N'FAIL'));

    DECLARE @Garbled NVARCHAR(40) = CONCAT(@A, N',,', @B);
    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @Garbled, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1; END TRY
    BEGIN CATCH SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE(); END CATCH;
    INSERT @Out VALUES (N'9c a list with an empty piece is refused', N'51000', CONCAT(@ErrNo, N' ', @Err), IIF(@ErrNo = 51000, N'PASS', N'FAIL'));

    SET @Err = NULL; SET @ErrNo = NULL;
    BEGIN TRY EXEC dbo.AssignEquipmentToOrder @OrderID = N'NO-SUCH-ORD', @EquipmentIDs = @Bl, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = @Car1; END TRY
    BEGIN CATCH SELECT @ErrNo = ERROR_NUMBER(), @Err = ERROR_MESSAGE(); END CATCH;
    INSERT @Out VALUES (N'9d an unknown order is refused', N'51001', CONCAT(@ErrNo, N' ', @Err), IIF(@ErrNo = 51001, N'PASS', N'FAIL'));

    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    INSERT @Out VALUES (N'9e the refused calls changed nothing', @Before, @S, IIF(@S = @Before, N'PASS', N'FAIL'));

    /* 10: ticket criterion 1 - a NEW car-day starts with the order's earliest day's equipment. */
    EXEC dbo.AssignCarToOrder @CarID = @Car1, @OrderNumber = @Order, @Date = @D4, @QuartersOfDay = N'0', @LoggedInUserEmail = @Email;
    EXEC sys.sp_executesql @StateSql, @StateParams, @s = @S OUTPUT, @w = @Wp, @a = @A, @b = @B, @c = @C, @x = @X, @c1 = @Car1, @c2 = @Car2, @d1 = @D1, @d2 = @D2, @d3 = @D3, @d4 = @D4;
    SET @Exp = N'A@1D1;A@1D2;A@1D4;B@1D2;X@1D1;X@1D4';
    INSERT @Out VALUES (N'10 a new car-day copies the earliest day (AssignCarToOrder)', @Exp, @S, IIF(@S = @Exp, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' line ', ERROR_LINE(), N': ', ERROR_MESSAGE()), N'FAIL');
END CATCH;

IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
