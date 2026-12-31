/*
    Tests: a calibrator or device on no car has no date                                 MBA-1046
    ---------------------------------------------------------------------------------------------
    Decision 2026-12-15 (Jira MBA-1046 39001, Eyal's retest 38953): a row on no car is "on the order,
    not on a car yet" and carries no day. Before, the date of the car-day it came off stayed on the
    row, so the busy lookup (app assignments.getManyByDates, dbo.GetAllCalibrators) still showed the
    person busy that day.

        1  dbo.RemoveCarAssignment puts a calibrator's and a device's last row back on no car, dateless
        2  ...and the busy lookup for that day no longer finds the calibrator on this order
        3  dbo.AssignCalibratorsToOrder with no car adds the calibrator with no date
        4  dbo.AssignCarToOrder on a new car-day takes the dateless row and gives it the car-day's date
        5  a move (@CarryCrew = 1) onto a car-day the order already has (empty) keeps the crew
        7  a plain assign of another slot on an emptied car-day (the scheduling grid) refills nobody
        6  dbo.AssignEquipmentToOrder with no car saves the device with no date

    An active order with no live calibrator rows, an active user, a car and a device, on 2030 dates,
    inside a transaction that is rolled back. Not for PROD.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-NoCarNoDate writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

DECLARE @Wp INT, @Order NCHAR(12), @Car INT, @Cal INT, @Cal2 INT, @Dev INT, @Dev2 INT, @Email NVARCHAR(100);
DECLARE @D1 DATE = '2030-08-05', @D2 DATE = '2030-08-06', @D3 DATE = '2030-08-07';

SELECT TOP 1 @Wp = wp.OrderWorkPlanId, @Order = wp.OrderNumber
FROM dbo.OrderWorkPlans AS wp
WHERE wp.IsCancelled = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.OrderWorkPlanId = wp.OrderWorkPlanId AND ca.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS md WHERE md.OrderWorkPlanId = wp.OrderWorkPlanId AND md.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS c WHERE c.OrderWorkPlanId = wp.OrderWorkPlanId AND c.AssignDate IN (@D1, @D2, @D3) AND c.IsDeleted = 0)
ORDER BY wp.OrderWorkPlanId DESC;

SELECT TOP 1 @Car = c.CarId FROM dbo.Cars AS c
WHERE NOT EXISTS (SELECT 1 FROM dbo.CarsToOrder AS x WHERE x.CarId = c.CarId AND x.AssignDate IN (@D1, @D2) AND x.IsDeleted = 0)
ORDER BY c.CarId;

SELECT TOP 1 @Cal = u.ID FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID AND ca.AssigmentDate IN (@D1, @D2) AND ca.IsDeleted = 0)
ORDER BY u.ID;
SELECT TOP 1 @Cal2 = u.ID FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.ID > @Cal
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID AND ca.AssigmentDate IN (@D1, @D2) AND ca.IsDeleted = 0)
ORDER BY u.ID;

/* An Available device (by name: status ids differ between STAGE and PROD), since
   dbo.AssignEquipmentToOrder refuses any other. */
SELECT TOP 1 @Dev = md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG = N'Available'
WHERE md.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS x WHERE x.MeasurementDeviceId = md.ID AND x.AssigmentDate IN (@D1, @D2, @D3) AND x.IsDeleted = 0)
ORDER BY md.ID;
/* A second one for check 6: @Dev rides the order's car-days by then, and since MBA-1111 a device
   on a car-day is not added to the no-car set. */
SELECT TOP 1 @Dev2 = md.ID FROM dbo.MeasurementDevices AS md
JOIN dbo.Statuses AS s ON s.StatusId = md.MeasurementDeviceStatusId AND s.StatusDescriptionENG = N'Available'
WHERE md.IsDeleted = 0 AND md.ID > @Dev
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS x WHERE x.MeasurementDeviceId = md.ID AND x.AssigmentDate IN (@D1, @D2, @D3) AND x.IsDeleted = 0)
ORDER BY md.ID;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.ID > 0 AND u.Email LIKE N'%@%' AND f.UserId = u.ID
ORDER BY u.ID;

IF @Wp IS NULL OR @Car IS NULL OR @Cal IS NULL OR @Cal2 IS NULL OR @Dev IS NULL OR @Dev2 IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an order, a car, two users, two devices', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @N INT, @NDev INT, @Busy INT;

BEGIN TRANSACTION;
BEGIN TRY
    /* A car-day with the calibrator and the device on it. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId, CreatedDate, IsDeleted)
    VALUES (@Wp, @Cal, @D1, NULL, @Car, SYSUTCDATETIME(), 0);
    INSERT dbo.MeasurementDevicesToOrderHeaders (OrderWorkPlanId, MeasurementDeviceId, CreatedByUserId, AssigmentDate, CarId)
    VALUES (@Wp, @Dev, 0, @D1, @Car);

    /* 1, 2: the car comes off that day. */
    EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @Wp, @AssigmentDate = @D1, @CarId = @Car, @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId = @Cal AND IsDeleted = 0 AND CarId IS NULL AND AssigmentDate IS NULL;
    SELECT @NDev = COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @Dev AND IsDeleted = 0 AND CarId IS NULL AND AssigmentDate IS NULL;
    INSERT @Out VALUES (N'1 removing the car leaves calibrator and device on the order, on no car, with no date', N'1 calibrator, 1 device',
        CONCAT(@N, N' calibrator, ', @NDev, N' device'), IIF(@N = 1 AND @NDev = 1, N'PASS', N'FAIL'));

    /* The app's busy lookup: live rows of that person dated that day. */
    SELECT @Busy = COUNT(*) FROM dbo.CalibratorsToWorkPlan AS cwp
    JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = cwp.OrderWorkPlanId AND wp.IsCancelled = 0
    WHERE cwp.IsDeleted = 0 AND cwp.CalibratorId = @Cal AND cwp.OrderWorkPlanId = @Wp
      AND CONVERT(NVARCHAR(10), cwp.AssigmentDate, 23) = CONVERT(NVARCHAR(10), @D1, 23);
    INSERT @Out VALUES (N'2 the busy lookup for that day no longer finds the calibrator on this order', N'0',
        CAST(@Busy AS NVARCHAR(10)), IIF(@Busy = 0, N'PASS', N'FAIL'));

    /* 3: a calibrator added with no car. */
    DECLARE @Ids NVARCHAR(20) = CAST(@Cal2 AS NVARCHAR(20));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D2, @CalibratorIDs = @Ids, @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId = @Cal2 AND IsDeleted = 0 AND CarId IS NULL AND AssigmentDate IS NULL;
    INSERT @Out VALUES (N'3 a calibrator added with no car has no date', N'1', CAST(@N AS NVARCHAR(10)), IIF(@N = 1, N'PASS', N'FAIL'));

    /* 4: a new car-day takes both dateless rows and dates them. */
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @D2, @QuartersOfDay = N'2', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId IN (@Cal, @Cal2) AND IsDeleted = 0 AND CarId = @Car AND AssigmentDate = @D2;
    SELECT @NDev = COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @Dev AND IsDeleted = 0 AND CarId = @Car AND AssigmentDate = @D2;
    INSERT @Out VALUES (N'4 a new car-day takes the dateless rows and gives them its date', N'2 calibrators, 1 device',
        CONCAT(@N, N' calibrators, ', @NDev, N' device'), IIF(@N = 2 AND @NDev = 1, N'PASS', N'FAIL'));

    /* 5: the app's move D2 -> D3 when the order already has an (empty) car-day on D3:
          AssignCarToOrder on the target, then RemoveCarAssignment on the source. */
    INSERT dbo.CarsToOrder (CarId, OrderWorkPlanId, AssignDate, AssignQuater0, UpdateUserID) VALUES (@Car, @Wp, @D3, 1, 0);
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @D3, @QuartersOfDay = N'2', @LoggedInUserEmail = @Email, @CarryCrew = 1;
    EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @Wp, @AssigmentDate = @D2, @CarId = @Car, @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CalibratorId IN (@Cal, @Cal2) AND IsDeleted = 0 AND CarId = @Car AND AssigmentDate = @D3;
    SELECT @NDev = COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @Dev AND IsDeleted = 0 AND CarId = @Car AND AssigmentDate = @D3;
    INSERT @Out VALUES (N'5 a move onto an existing empty car-day keeps the crew', N'2 calibrators, 1 device on D3',
        CONCAT(@N, N' calibrators, ', @NDev, N' device on D3'), IIF(@N = 2 AND @NDev = 1, N'PASS', N'FAIL'));

    /* 6: the equipment dialog with no car. (It replaces the order's no-car set, MBA-1111; @Dev2
          is on none of the order's car-days, so the no-car set takes it.) */
    DECLARE @DevIds NVARCHAR(20) = CAST(@Dev2 AS NVARCHAR(20));
    EXEC dbo.AssignEquipmentToOrder @OrderID = @Order, @EquipmentIDs = @DevIds, @CheckDate = @D1, @LoggedInUserEmail = @Email, @CarId = NULL;
    SELECT @NDev = COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND MeasurementDeviceId = @Dev2 AND IsDeleted = 0 AND CarId IS NULL AND AssigmentDate IS NULL;
    INSERT @Out VALUES (N'6 a device saved with no car has no date', N'1', CAST(@NDev AS NVARCHAR(10)), IIF(@NDev = 1, N'PASS', N'FAIL'));

    /* 7: the scheduling grid ticks another slot on a car-day that was emptied on purpose. */
    DECLARE @Ids2 NVARCHAR(40) = CONCAT(@Cal, N',', @Cal2);
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D3, @CalibratorIDs = N'', @Note = NULL, @CarId = @Car, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    DECLARE @Emptied INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CarId = @Car AND AssigmentDate = @D3 AND IsDeleted = 0);
    EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @D3, @QuartersOfDay = N'3', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND CarId = @Car AND AssigmentDate = @D3 AND IsDeleted = 0;
    INSERT @Out VALUES (N'7 ticking another slot on an emptied car-day refills nobody', N'emptied 0, after 0',
        CONCAT(N'emptied ', @Emptied, N', after ', @N), IIF(@Emptied = 0 AND @N = 0, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    SET @Err = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE(), N' (line ', ERROR_LINE(), N')'), 400);
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
IF @Err IS NOT NULL INSERT @Out VALUES (N'run', N'no error', @Err, N'FAIL');

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
