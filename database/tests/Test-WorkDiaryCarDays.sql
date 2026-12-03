/*
    Tests for the work diary car-days                                                  MBA-1046
        dbo.AssignCarToOrder (calibrators and equipment follow the car)
        dbo.GetWorkPlanData  (@Page = 'external-orders', the "כיולי חוץ" -> "יומן עבודה" week)
    ---------------------------------------------------------------------------------------------
    Builds one order's car-days from scratch, inside a transaction that is rolled back at the
    end, so the file leaves the database as it found it. The order is one that the diary already
    lists (so every other page filter passes); its live car, calibrator and equipment rows are
    soft-deleted inside the transaction first. Dates are in 2030, clear of real work.

    The scene, as dbo.AssignCalibratorsToOrder leaves it: a calibrator and a device on the order
    with a date (D0) and no car. Then:
        car A on D1 (D1 <> D0)  -> adopts both rows                          (cases 1, 2)
        diary week of D1         -> lists the order, placed on D1            (case 3)
        car B on D2              -> copies them from car A's day             (case 4)
        diary week of D2 only    -> placed on D2, not on D1                  (case 5)
        car C on D1              -> the calibrator is not copied: already on car A that day (6)

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkDiaryCarDays rewrites an order inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(20));

/* GetWorkPlanData's 36 columns, all as text: INSERT ... EXEC converts each value. */
DROP TABLE IF EXISTS #WP;
CREATE TABLE #WP (OrderNumber NVARCHAR(MAX), CalibDate NVARCHAR(MAX), CustomerId NVARCHAR(MAX), OrderWorkPlanId NVARCHAR(MAX),
    SpecialCares NVARCHAR(MAX), ClientName NVARCHAR(MAX), Location NVARCHAR(MAX), WorkPlanOpenDate NVARCHAR(MAX),
    SpecialCareENG NVARCHAR(MAX), SpecialCareHEB NVARCHAR(MAX), Cars NVARCHAR(MAX), EquipmentIds NVARCHAR(MAX),
    EquipmentNames NVARCHAR(MAX), Calibrators NVARCHAR(MAX), CoordinatorMabaNumber NVARCHAR(MAX), Notes NVARCHAR(MAX),
    MainCategory NVARCHAR(MAX), IsCancelled NVARCHAR(MAX), CustomerPackingExists NVARCHAR(MAX), ExpectedReturnDate NVARCHAR(MAX),
    ActualReturnDate NVARCHAR(MAX), CalibratorMabaNumber NVARCHAR(MAX), HasContactInfo NVARCHAR(MAX), ShippingDoc NVARCHAR(MAX),
    LatestOrderNote NVARCHAR(MAX), OrderNotesCount NVARCHAR(MAX), ClientConfirmationStatus NVARCHAR(MAX), ShipTypeDesc NVARCHAR(MAX),
    PrintedReport NVARCHAR(MAX), ReceivingDate NVARCHAR(MAX), WorkPlanStatus NVARCHAR(MAX), CustomerComment NVARCHAR(MAX),
    OrderInstructions NVARCHAR(MAX), PlacementDate NVARCHAR(MAX), BoxesCount NVARCHAR(MAX), ItemsCount NVARCHAR(MAX));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Wp INT, @Order NCHAR(12), @Cal INT, @CalEmail NVARCHAR(100), @Device INT, @CarA INT, @CarB INT, @CarC INT, @Email NVARCHAR(100);
DECLARE @D0 DATE = '2030-03-03', @D1 DATE = '2030-03-06', @D2 DATE = '2030-03-12';

INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = N'2020-01-01', @DateTo = N'2029-12-31',
    @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders';
/* An order whose source some active calibrator can see (the diary filters by source). */
SELECT TOP 1 @Wp = CAST(w.OrderWorkPlanId AS INT), @Order = w.OrderNumber
FROM #WP AS w
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT)
WHERE EXISTS (SELECT 1 FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
              WHERE u.IsActive = 1 AND f.UserId = u.ID AND (f.SourceId IS NULL OR f.SourceId = wp.SourceId)
                AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID))
ORDER BY CAST(w.OrderWorkPlanId AS INT);

/* A calibrator with an e-mail the diary can be asked for, free on all three days, and of the
   order's source: the diary shows a user with a source only orders of that source. */
SELECT TOP 1 @Cal = u.ID, @CalEmail = u.Email
FROM dbo.Users AS u
CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND f.UserId = u.ID
  AND (f.SourceId IS NULL OR f.SourceId = (SELECT wp.SourceId FROM dbo.OrderWorkPlans AS wp WHERE wp.OrderWorkPlanId = @Wp))
  AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID AND ca.AssigmentDate IN (@D0, @D1, @D2) AND ca.IsDeleted = 0)
ORDER BY u.ID;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.GetSourceFilterByEmail(u.Email) AS f WHERE f.UserId IS NOT NULL)
ORDER BY u.ID;

SELECT TOP 1 @Device = MeasurementDeviceId FROM dbo.MeasurementDevicesToOrderHeaders ORDER BY MeasurementDeviceId;
SELECT @CarA = MIN(CarId) FROM dbo.Cars;
SELECT @CarB = MIN(CarId) FROM dbo.Cars WHERE CarId > @CarA;
SELECT @CarC = MIN(CarId) FROM dbo.Cars WHERE CarId > @CarB;

IF @Wp IS NULL OR @Cal IS NULL OR @Email IS NULL OR @Device IS NULL OR @CarC IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an order in the diary, a calibrator, a device, three cars', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @N INT, @Placed NVARCHAR(MAX), @Listed INT;

BEGIN TRANSACTION;
BEGIN TRY
    UPDATE dbo.CarsToOrder SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    UPDATE dbo.CalibratorsToWorkPlan SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;

    /* What dbo.AssignCalibratorsToOrder writes: the start date, no car. */
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId, CreatedDate, IsDeleted)
    VALUES (@Wp, @Cal, @D0, NULL, NULL, GETDATE(), 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, CreatedByUserId, AssigmentDate, CarId)
    VALUES (@Wp, @Device, 0, @D0, NULL);

    /* car A on D1 */
    EXEC dbo.AssignCarToOrder @CarID = @CarA, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;

    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarA AND AssigmentDate = @D1 AND CalibratorId = @Cal;
    INSERT @Out VALUES (N'1 car on another day adopts the calibrator with no car', N'1 on car A / D1, 0 left on no car',
        CONCAT(@N, N' on car A / D1, ', (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId IS NULL), N' left on no car'),
        IIF(@N = 1 AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId IS NULL), N'PASS', N'FAIL'));

    SELECT @N = COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarA AND AssigmentDate = @D1;
    INSERT @Out VALUES (N'2 ... and the device with no car', N'1', CAST(@N AS NVARCHAR(10)), IIF(@N = 1, N'PASS', N'FAIL'));

    /* diary, week of D1, as the calibrator */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = '2030-03-03', @DateTo = '2030-03-08',
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail;
    SELECT @Listed = COUNT(*), @Placed = MAX(PlacementDate) FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp;
    INSERT @Out VALUES (N'3 the diary week of D1 lists the order on D1', N'listed, placed 2030-03-06',
        CONCAT(IIF(@Listed = 1, N'listed', N'not listed'), N', placed ', ISNULL(LEFT(@Placed, 10), N'-')),
        IIF(@Listed = 1 AND LEFT(@Placed, 10) = N'2030-03-06', N'PASS', N'FAIL'));

    /* car B on D2: a car the order never used */
    EXEC dbo.AssignCarToOrder @CarID = @CarB, @OrderNumber = @Order, @Date = @D2, @QuartersOfDay = N'2,3', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarB AND AssigmentDate = @D2 AND CalibratorId = @Cal;
    INSERT @Out VALUES (N'4 a car the order never used gets the calibrator and device', N'1 calibrator, 1 device',
        CONCAT(@N, N' calibrator, ', (SELECT COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarB AND AssigmentDate = @D2), N' device'),
        IIF(@N = 1 AND EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarB AND AssigmentDate = @D2), N'PASS', N'FAIL'));

    /* diary, week of D2 only */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = '2030-03-10', @DateTo = '2030-03-15',
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail;
    SELECT @Listed = COUNT(*), @Placed = MAX(PlacementDate) FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp;
    INSERT @Out VALUES (N'5 a later week places a multi-day order on its day in that week', N'listed, placed 2030-03-12',
        CONCAT(IIF(@Listed = 1, N'listed', N'not listed'), N', placed ', ISNULL(LEFT(@Placed, 10), N'-')),
        IIF(@Listed = 1 AND LEFT(@Placed, 10) = N'2030-03-12', N'PASS', N'FAIL'));

    /* car C on D1, where the calibrator already rides car A */
    EXEC dbo.AssignCarToOrder @CarID = @CarC, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'2', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarC AND AssigmentDate = @D1;
    INSERT @Out VALUES (N'6 a second car the same day does not take a calibrator already on a car', N'0', CAST(@N AS NVARCHAR(10)), IIF(@N = 0, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    SET @Err = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE(), N' (line ', ERROR_LINE(), N')'), 400);
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;

IF @Err IS NOT NULL
    INSERT @Out VALUES (N'run', N'no error', @Err, N'FAIL');

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
