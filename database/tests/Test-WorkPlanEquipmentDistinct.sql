/*
    Tests for dbo.GetWorkPlanData's order-level equipment list                       MBA-1111
    ---------------------------------------------------------------------------------------------
    Equipment is saved per car-day since MBA-1111, so a device used on three days has three live
    rows. EquipmentIds / EquipmentNames must still name it once per order (header item 8), in the
    order the devices were first added, with no-car rows counted and deleted rows not. Moving a
    device from no car onto a car-day (new row, old one soft-deleted) must not reorder the list
    (PR #155 review).

    Takes an external order that GetWorkPlanData already lists (so every page filter passes),
    soft-deletes its live equipment rows and writes its own inside a transaction that is rolled
    back. Dates are in 2030. Not for PROD.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkPlanEquipmentDistinct writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(400), Actual NVARCHAR(400), Result NVARCHAR(20));

/* GetWorkPlanData's 33 columns, all as text (same shape as Test-WorkDiaryCarDays). */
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

DECLARE @Wp INT, @Order NVARCHAR(20), @Car INT, @A INT, @B INT, @C INT, @DescA NVARCHAR(400), @DescB NVARCHAR(400);
DECLARE @D1 DATE = '2030-10-07', @D2 DATE = '2030-10-08', @D3 DATE = '2030-10-09';

IF @AdminEmail IS NOT NULL
BEGIN
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderBy = N'OrderWorkPlanId', @OrderByAsc = 0,
        @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SELECT TOP 1 @Wp = CAST(w.OrderWorkPlanId AS INT), @Order = LTRIM(RTRIM(w.OrderNumber)) FROM #WP AS w ORDER BY CAST(w.OrderWorkPlanId AS INT) DESC;
END;

SELECT TOP 1 @Car = c.CarId FROM dbo.Cars AS c ORDER BY c.CarId;

/* Three devices with distinct, non-empty descriptions (STRING_AGG skips a NULL name). */
DECLARE @Dev TABLE (Seq INT IDENTITY, Id INT, Description NVARCHAR(400));
INSERT @Dev (Id, Description)
SELECT TOP 3 x.ID, x.Description FROM (
    SELECT md.ID, md.Description, ROW_NUMBER() OVER (PARTITION BY md.Description ORDER BY md.ID) AS rn
    FROM dbo.MeasurementDevices AS md
    WHERE md.IsDeleted = 0 AND NULLIF(LTRIM(RTRIM(md.Description)), N'') IS NOT NULL
      /* no earlier row on the test order, live or deleted: it would decide the device's place */
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS h WHERE h.OrderWorkPlanId = @Wp AND h.MeasurementDeviceId = md.ID)) AS x
WHERE x.rn = 1
ORDER BY x.ID;
SELECT @A = Id, @DescA = LTRIM(RTRIM(Description)) FROM @Dev WHERE Seq = 1;
SELECT @B = Id, @DescB = LTRIM(RTRIM(Description)) FROM @Dev WHERE Seq = 2;
SELECT @C = Id FROM @Dev WHERE Seq = 3;

IF @AdminEmail IS NULL OR @Wp IS NULL OR @Car IS NULL OR @C IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'a SuperAdmin, a listed external order, a car, three named devices', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Ids NVARCHAR(MAX), @Names NVARCHAR(MAX), @Exp NVARCHAR(400);

BEGIN TRANSACTION;
BEGIN TRY
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;

    /* B added first (no car), then A on three days and again on no car, C only as a deleted row.
       Then B moves onto a car-day the way AssignEquipmentToOrder rule 3 does it: its no-car row is
       soft-deleted and a new row (higher id than all of A's) is inserted. B must stay first. */
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @B, NULL, NULL, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @A, @D1, @Car, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @A, @D2, @Car, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @A, @D3, @Car, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @A, NULL, NULL, 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @C, @D1, @Car, 1);
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1
    WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @B AND CarId IS NULL AND IsDeleted = 0;
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, AssigmentDate, CarId, IsDeleted) VALUES (@Wp, @B, @D2, @Car, 0);

    TRUNCATE TABLE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @OrderNumber = @Order, @OrderBy = N'OrderWorkPlanId',
        @Page = N'external-schedule', @LoggedInUserEmail = @AdminEmail;
    SELECT @Ids = w.EquipmentIds, @Names = w.EquipmentNames FROM #WP AS w WHERE CAST(w.OrderWorkPlanId AS INT) = @Wp;

    SET @Exp = CONCAT(@B, N', ', @A);
    INSERT @Out VALUES (N'1 EquipmentIds: each device once, first-added order kept after a move, deleted one out', @Exp, ISNULL(@Ids, N'(order not returned)'),
        IIF(@Ids = @Exp, N'PASS', N'FAIL'));
    SET @Exp = CONCAT(@DescB, N', ', @DescA);
    INSERT @Out VALUES (N'2 EquipmentNames: the same, by name', @Exp, ISNULL(@Names, N'(order not returned)'),
        IIF(@Names = @Exp, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' line ', ERROR_LINE(), N': ', ERROR_MESSAGE()), N'FAIL');
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
