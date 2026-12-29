/*
    Tests for dbo.GetWorkPlanData's car filter and unnamed equipment                 MBA-1120
    ---------------------------------------------------------------------------------------------
    a. @CarsIds returns the orders the requested cars drive on a live car-day (header item 9a).
       It used to put the car id where the order id belongs, so it matched an order only when its
       id happened to equal a car id. With @DateFrom/@DateTo only car-days inside the range count.
    b. A device with no Description is listed in EquipmentNames as its MABA number (else '-'), so
       EquipmentNames has as many entries as EquipmentIds (header item 9b). STRING_AGG used to
       skip it.

    Takes an external order that GetWorkPlanData already lists (so every page filter passes),
    soft-deletes its live car and equipment rows, writes its own and blanks one device's name,
    all inside a transaction that is rolled back. Dates are in 2030. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkPlanCarFilterNullName writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(400), Actual NVARCHAR(400), Result NVARCHAR(20));

/* GetWorkPlanData's 33 columns, all as text (same shape as Test-WorkPlanEquipmentDistinct). */
DROP TABLE IF EXISTS #WP;
CREATE TABLE #WP (OrderNumber NVARCHAR(MAX), CalibDate NVARCHAR(MAX), CustomerId NVARCHAR(MAX), OrderWorkPlanId NVARCHAR(MAX),
    ClientName NVARCHAR(MAX), Location NVARCHAR(MAX), WorkPlanOpenDate NVARCHAR(MAX),
    Cars NVARCHAR(MAX), EquipmentIds NVARCHAR(MAX),
    EquipmentNames NVARCHAR(MAX), Calibrators NVARCHAR(MAX), CoordinatorMabaNumber NVARCHAR(MAX), Notes NVARCHAR(MAX),
    MainCategory NVARCHAR(MAX), IsCancelled NVARCHAR(MAX), CustomerPackingExists NVARCHAR(MAX), ExpectedReturnDate NVARCHAR(MAX),
    ActualReturnDate NVARCHAR(MAX), CalibratorMabaNumber NVARCHAR(MAX), HasContactInfo NVARCHAR(MAX), ShippingDoc NVARCHAR(MAX),
    LatestOrderNote NVARCHAR(MAX), OrderNotesCount NVARCHAR(MAX), ClientConfirmationStatus NVARCHAR(MAX), ShipTypeDesc NVARCHAR(MAX),
    PrintedReport NVARCHAR(MAX), ReceivingDate NVARCHAR(MAX), WorkPlanStatus NVARCHAR(MAX), CustomerComment NVARCHAR(MAX),
    OrderInstructions NVARCHAR(MAX), PlacementDate NVARCHAR(MAX), BoxesCount NVARCHAR(MAX), ItemsCount NVARCHAR(MAX));

/* MBA-927: GetWorkPlanData refuses a call with no e-mail; a SuperAdmin sees every company's orders. */
DECLARE @AdminEmail NVARCHAR(100) = (SELECT TOP 1 f_u.Email FROM dbo.Users AS f_u CROSS APPLY dbo.GetSourceFilterByEmail(f_u.Email) AS f
                                     WHERE f_u.IsActive = 1 AND f.IsSuperAdmin = 1 ORDER BY f_u.ID);

DECLARE @Wp INT, @Order NVARCHAR(20), @Car1 INT, @Car2 INT, @Car3 INT;
DECLARE @D1 DATE = '2030-11-04', @D2 DATE = '2030-11-05';

IF @AdminEmail IS NOT NULL
BEGIN
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderBy = N'OrderWorkPlanId', @OrderByAsc = 0,
        @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SELECT TOP 1 @Wp = CAST(w.OrderWorkPlanId AS INT), @Order = LTRIM(RTRIM(w.OrderNumber)) FROM #WP AS w ORDER BY CAST(w.OrderWorkPlanId AS INT) DESC;
END;

/* Three cars whose ids are not the order's id: the old bug matched an order id equal to a car id. */
DECLARE @CarList TABLE (Seq INT IDENTITY, Id INT);
INSERT @CarList (Id) SELECT TOP 3 c.CarId FROM dbo.Cars AS c WHERE c.CarId <> ISNULL(@Wp, -1) ORDER BY c.CarId;
SELECT @Car1 = Id FROM @CarList WHERE Seq = 1;
SELECT @Car2 = Id FROM @CarList WHERE Seq = 2;
SELECT @Car3 = Id FROM @CarList WHERE Seq = 3;

/* Three named devices with no earlier row on the test order; the middle one loses its name below. */
DECLARE @Dev TABLE (Seq INT IDENTITY, Id INT, Description NVARCHAR(400), MabaID NVARCHAR(100));
INSERT @Dev (Id, Description, MabaID)
SELECT TOP 3 x.ID, x.Description, x.MabaID FROM (
    SELECT md.ID, md.Description, CAST(md.MabaID AS NVARCHAR(100)) AS MabaID,
           ROW_NUMBER() OVER (PARTITION BY md.Description ORDER BY md.ID) AS rn
    FROM dbo.MeasurementDevices AS md
    WHERE md.IsDeleted = 0 AND NULLIF(LTRIM(RTRIM(md.Description)), N'') IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS h WHERE h.OrderWorkPlanId = @Wp AND h.MeasurementDeviceId = md.ID)) AS x
WHERE x.rn = 1
ORDER BY x.ID;
DECLARE @A INT, @N INT, @B INT, @DescA NVARCHAR(400), @DescB NVARCHAR(400), @NoNameAs NVARCHAR(100);
SELECT @A = Id, @DescA = LTRIM(RTRIM(Description)) FROM @Dev WHERE Seq = 1;
SELECT @N = Id, @NoNameAs = COALESCE(NULLIF(LTRIM(RTRIM(MabaID)), N''), N'-') FROM @Dev WHERE Seq = 2;
SELECT @B = Id, @DescB = LTRIM(RTRIM(Description)) FROM @Dev WHERE Seq = 3;

IF @AdminEmail IS NULL OR @Wp IS NULL OR @Car3 IS NULL OR @B IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'a SuperAdmin, a listed external order, three cars, three named devices', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @CarsArg NVARCHAR(100), @Listed BIT, @Ids NVARCHAR(MAX), @Names NVARCHAR(MAX), @Exp NVARCHAR(400);

BEGIN TRANSACTION;
BEGIN TRY
    /* The order drives car 1 on D1 and car 2 on D2; car 3 only on a deleted row. */
    UPDATE dbo.CarsToOrder SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    DELETE dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND CarId IN (@Car1, @Car2, @Car3) AND AssignDate IN (@D1, @D2);  -- PK room; rolled back
    INSERT dbo.CarsToOrder (CarId, OrderWorkPlanId, AssignDate, AssignQuater0, CreatedDate, IsDeleted)
    VALUES (@Car1, @Wp, @D1, 1, SYSUTCDATETIME(), 0),
           (@Car2, @Wp, @D2, 1, SYSUTCDATETIME(), 0),
           (@Car3, @Wp, @D1, 1, SYSUTCDATETIME(), 1);

    /* 1. a car the order drives: listed */
    SET @CarsArg = CAST(@Car1 AS NVARCHAR(20));
    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @CarsIds = @CarsArg,
        @OrderBy = N'OrderWorkPlanId', @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SET @Listed = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'1a car on a live car-day: order listed', N'1', CAST(@Listed AS NVARCHAR(10)), IIF(@Listed = 1, N'PASS', N'FAIL'));

    /* 2. a car the order had only on a deleted row: not listed */
    SET @CarsArg = CAST(@Car3 AS NVARCHAR(20));
    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @CarsIds = @CarsArg,
        @OrderBy = N'OrderWorkPlanId', @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SET @Listed = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'1b car only on a deleted car-day: order not listed', N'0', CAST(@Listed AS NVARCHAR(10)), IIF(@Listed = 0, N'PASS', N'FAIL'));

    /* 3. two cars in the list, one of them the order's (as the app sends "5,7") */
    SET @CarsArg = CONCAT(@Car3, N',', @Car2);
    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @CarsIds = @CarsArg,
        @OrderBy = N'OrderWorkPlanId', @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SET @Listed = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'1c list of cars, one on the order: order listed', N'1', CAST(@Listed AS NVARCHAR(10)), IIF(@Listed = 1, N'PASS', N'FAIL'));

    /* 4. car 1 with the date range on ITS day: listed */
    SET @CarsArg = CAST(@Car1 AS NVARCHAR(20));
    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @CarsIds = @CarsArg,
        @DateFrom = @D1, @DateTo = @D1, @OrderBy = N'OrderWorkPlanId', @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SET @Listed = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'1d car + date range on its day: order listed', N'1', CAST(@Listed AS NVARCHAR(10)), IIF(@Listed = 1, N'PASS', N'FAIL'));

    /* 5. car 1 with the date range on car 2's day: the order has a car-day in the range (so the
          date filter alone would keep it), but not with car 1 - not listed */
    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @CarsIds = @CarsArg,
        @DateFrom = @D2, @DateTo = @D2, @OrderBy = N'OrderWorkPlanId', @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SET @Listed = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'1e car + date range on another car''s day: order not listed', N'0', CAST(@Listed AS NVARCHAR(10)), IIF(@Listed = 0, N'PASS', N'FAIL'));

    /* b. A, then the unnamed device, then B. Before the fix EquipmentNames read "A, B" against
          three ids, so B's name sat next to the unnamed device's id. */
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    UPDATE dbo.MeasurementDevices SET Description = NULL WHERE ID = @N;
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @A, NULL, NULL, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @N, NULL, NULL, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @B, NULL, NULL, 0);

    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @OrderBy = N'OrderWorkPlanId',
        @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SELECT @Ids = w.EquipmentIds, @Names = w.EquipmentNames FROM #WP AS w WHERE CAST(w.OrderWorkPlanId AS INT) = @Wp;

    SET @Exp = CONCAT(@A, N', ', @N, N', ', @B);
    INSERT @Out VALUES (N'2a EquipmentIds: all three devices', @Exp, ISNULL(@Ids, N'(order not returned)'),
        IIF(@Ids = @Exp, N'PASS', N'FAIL'));
    SET @Exp = CONCAT(@DescA, N', ', @NoNameAs, N', ', @DescB);
    INSERT @Out VALUES (N'2b EquipmentNames: unnamed device shown as its MABA number, in its place', @Exp, ISNULL(@Names, N'(order not returned)'),
        IIF(@Names = @Exp, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' line ', ERROR_LINE(), N': ', ERROR_MESSAGE()), N'FAIL');
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
