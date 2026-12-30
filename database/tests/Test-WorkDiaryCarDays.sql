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
        remove B / D2, then A / D1 -> deleted, then back on no car (still on the order) (7, 8)
        car A on D1 again        -> taken back (app #235's write-back)      (9)
        calibrators dialog again -> no second row, no notification          (10)
        two no-car rows, car B   -> one taken, the other dropped            (11)
        busy on another order's car that day -> not taken, not in diary    (12)

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkDiaryCarDays rewrites two orders inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

/* GetWorkPlanData's 33 columns, all as text: INSERT ... EXEC converts each value.
   MBA-940 removed its three special-care columns; against an older GetWorkPlanData this fails. */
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

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Wp2 INT, @Order2 NCHAR(12), @Wp INT, @Order NCHAR(12), @Cal INT, @CalEmail NVARCHAR(100), @Device INT, @CarA INT, @CarB INT, @CarC INT, @Email NVARCHAR(100);
DECLARE @D0 DATE = '2030-03-03', @D1 DATE = '2030-03-06', @D2 DATE = '2030-03-12', @D3 DATE = '2030-03-19';

/* MBA-927: GetWorkPlanData refuses a call with no e-mail; a SuperAdmin sees every company's orders. */
DECLARE @AdminEmail NVARCHAR(100) = (SELECT TOP 1 f_u.Email FROM dbo.Users AS f_u CROSS APPLY dbo.GetSourceFilterByEmail(f_u.Email) AS f
                                     WHERE f_u.IsActive = 1 AND f.IsSuperAdmin = 1 ORDER BY f_u.ID);
IF @AdminEmail IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an active SuperAdmin to list every company''s diary', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = N'2020-01-01', @DateTo = N'2029-12-31',
    @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @AdminEmail;
/* An order whose source some active calibrator can see (the diary filters by source). */
SELECT TOP 1 @Wp = CAST(w.OrderWorkPlanId AS INT), @Order = w.OrderNumber
FROM #WP AS w
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT)
WHERE EXISTS (SELECT 1 FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
              WHERE u.IsActive = 1 AND f.UserId = u.ID AND f.IsSuperAdmin = 0 AND (f.SourceId IS NULL OR f.SourceId = wp.SourceId)
                AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID))
ORDER BY CAST(w.OrderWorkPlanId AS INT);

/* A second diary order of the same source, for the "busy on another order's car" case. */
SELECT TOP 1 @Wp2 = CAST(w.OrderWorkPlanId AS INT), @Order2 = w.OrderNumber
FROM #WP AS w
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT)
WHERE CAST(w.OrderWorkPlanId AS INT) <> @Wp
  AND wp.SourceId = (SELECT SourceId FROM dbo.OrderWorkPlans WHERE OrderWorkPlanId = @Wp)
ORDER BY CAST(w.OrderWorkPlanId AS INT);

/* A calibrator with an e-mail the diary can be asked for, free on all three days, and of the
   order's source: the diary shows a user with a source only orders of that source. */
SELECT TOP 1 @Cal = u.ID, @CalEmail = u.Email
FROM dbo.Users AS u
CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND f.UserId = u.ID
  /* MBA-927: a NULL SourceId is "all companies" only for SuperAdmin; anyone else with no company is
     refused, so such a calibrator gets the order's company inside the transaction below. STAGE's
     calibrators are all on gmail, with no company. Never a SuperAdmin: @ScopeToLoggedInUser does not
     limit a SuperAdmin's diary, so the "not listed" cases would fail. */
  AND f.IsSuperAdmin = 0
  AND (f.SourceId IS NULL OR f.SourceId = (SELECT wp.SourceId FROM dbo.OrderWorkPlans AS wp WHERE wp.OrderWorkPlanId = @Wp))
  AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ca WHERE ca.CalibratorId = u.ID AND ca.AssigmentDate IN (@D0, @D1, @D2, @D3) AND ca.IsDeleted = 0)
ORDER BY u.ID;

SELECT TOP 1 @Email = u.Email FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.GetSourceFilterByEmail(u.Email) AS f WHERE f.UserId IS NOT NULL)
ORDER BY u.ID;

SELECT TOP 1 @Device = MeasurementDeviceId FROM dbo.MeasurementDevicesToOrderHeaders ORDER BY MeasurementDeviceId;
SELECT @CarA = MIN(CarId) FROM dbo.Cars;
SELECT @CarB = MIN(CarId) FROM dbo.Cars WHERE CarId > @CarA;
SELECT @CarC = MIN(CarId) FROM dbo.Cars WHERE CarId > @CarB;

IF @Wp IS NULL OR @Wp2 IS NULL OR @Cal IS NULL OR @Email IS NULL OR @Device IS NULL OR @CarC IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'an order in the diary, a calibrator, a device, three cars', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err NVARCHAR(400), @N INT, @Placed NVARCHAR(MAX), @Listed INT;

BEGIN TRANSACTION;
BEGIN TRY
    /* MBA-927: a calibrator with no company is refused by GetWorkPlanData; give them the order's. */
    UPDATE u SET SourceId = (SELECT wp.SourceId FROM dbo.OrderWorkPlans AS wp WHERE wp.OrderWorkPlanId = @Wp)
    FROM dbo.Users AS u CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
    WHERE u.ID = @Cal AND f.UserId = u.ID AND f.IsSuperAdmin = 0 AND f.SourceId IS NULL;

    UPDATE dbo.CarsToOrder SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    UPDATE dbo.CalibratorsToWorkPlan SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;
    UPDATE dbo.MeasurementDevicesToOrderHeaders SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0;

    /* What dbo.AssignCalibratorsToOrder writes: the start date, no car. */
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId, CreatedDate, IsDeleted)
    VALUES (@Wp, @Cal, @D0, NULL, NULL, SYSUTCDATETIME(), 0);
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
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail, @ScopeToLoggedInUser = 1;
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
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail, @ScopeToLoggedInUser = 1;
    SELECT @Listed = COUNT(*), @Placed = MAX(PlacementDate) FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp;
    INSERT @Out VALUES (N'5 a later week places a multi-day order on its day in that week', N'listed, placed 2030-03-12',
        CONCAT(IIF(@Listed = 1, N'listed', N'not listed'), N', placed ', ISNULL(LEFT(@Placed, 10), N'-')),
        IIF(@Listed = 1 AND LEFT(@Placed, 10) = N'2030-03-12', N'PASS', N'FAIL'));

    /* car C on D1, where the calibrator already rides car A */
    EXEC dbo.AssignCarToOrder @CarID = @CarC, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'2', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId = @CarC AND AssigmentDate = @D1;
    INSERT @Out VALUES (N'6 a second car the same day does not take a calibrator already on a car', N'0', CAST(@N AS NVARCHAR(10)), IIF(@N = 0, N'PASS', N'FAIL'));

    /* 7. remove car B / D2: the calibrator is still on car A / D1, so this row is deleted */
    EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @Wp, @AssigmentDate = @D2, @CarId = @CarB, @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal;
    DECLARE @OnA INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND CarId = @CarA AND AssigmentDate = @D1);
    INSERT @Out VALUES (N'7 removing one of two car-days deletes that day only', N'1 live row, on car A / D1',
        CONCAT(@N, N' live row, ', @OnA, N' on car A / D1'), IIF(@N = 1 AND @OnA = 1, N'PASS', N'FAIL'));

    /* 8. remove car A / D1, their last car-day: back on no car, still on the order */
    EXEC dbo.RemoveCarAssignment @OrderWorkPlanId = @Wp, @AssigmentDate = @D1, @CarId = @CarA, @LoggedInUserEmail = @Email;
    DECLARE @CalAll INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal);
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND CarId IS NULL;
    DECLARE @DevNoCar INT = (SELECT COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CarId IS NULL);
    INSERT @Out VALUES (N'8 removing the last car-day keeps calibrator and device on the order', N'calibrator 1 of 1 on no car; device 1 on no car',
        CONCAT(N'calibrator ', @N, N' of ', @CalAll, N' on no car; device ', @DevNoCar, N' on no car'),
        IIF(@N = 1 AND @CalAll = 1 AND @DevNoCar = 1, N'PASS', N'FAIL'));

    /* 9. a car on that day again (app #235 writing a refused edit back) brings them back */
    /* PK_CarsToOrder is (AssignDate, OrderWorkPlanId, CarId, CreatedDate) with CreatedDate in whole
       seconds. Case 1 created this car-day moments ago, so re-creating it in the same second would
       collide with the deleted row - a test artefact; real removals are of rows created earlier. */
    WAITFOR DELAY '00:00:01.100';
    EXEC dbo.AssignCarToOrder @CarID = @CarA, @OrderNumber = @Order, @Date = @D1, @QuartersOfDay = N'0,1', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND CarId = @CarA AND AssigmentDate = @D1;
    INSERT @Out VALUES (N'9 writing the day back restores the calibrator', N'1', CAST(@N AS NVARCHAR(10)), IIF(@N = 1, N'PASS', N'FAIL'));

    /* 10. the calibrators dialog saved again with no car: no second row, no notification */
    DECLARE @Notes0 INT = (SELECT COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @Wp);
    DECLARE @CalIds NVARCHAR(20) = CAST(@Cal AS NVARCHAR(20));
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D0, @CalibratorIDs = @CalIds, @Note = NULL, @CarId = NULL, @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal;
    DECLARE @NewNotes INT = (SELECT COUNT(*) FROM dbo.CalibratorNotifications WHERE OrderWorkPlanId = @Wp) - @Notes0;
    INSERT @Out VALUES (N'10 saving the calibrators dialog again adds no row and no notification', N'1 row, 0 new notifications',
        CONCAT(@N, N' row, ', @NewNotes, N' new notifications'), IIF(@N = 1 AND @NewNotes = 0, N'PASS', N'FAIL'));

    /* 11. two no-car rows of one calibrator: one is taken onto the car-day, the other dropped */
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId, CreatedDate, IsDeleted)
    VALUES (@Wp, @Cal, @D0, NULL, NULL, SYSUTCDATETIME(), 0), (@Wp, @Cal, @D2, NULL, NULL, SYSUTCDATETIME(), 0);
    EXEC dbo.AssignCarToOrder @CarID = @CarB, @OrderNumber = @Order, @Date = @D2, @QuartersOfDay = N'2,3', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND CarId = @CarB AND AssigmentDate = @D2;
    DECLARE @NoCarLeft INT = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND CarId IS NULL);
    INSERT @Out VALUES (N'11 duplicate no-car rows: one taken onto the car-day, none left', N'1 on car B / D2, 0 on no car',
        CONCAT(@N, N' on car B / D2, ', @NoCarLeft, N' on no car'), IIF(@N = 1 AND @NoCarLeft = 0, N'PASS', N'FAIL'));

    /* 12. on the order with no car, but riding another order's car that day: not taken onto this
           order's car-day, and the diary does not list this order for them */
    UPDATE dbo.CarsToOrder SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp2 AND IsDeleted = 0;
    UPDATE dbo.CalibratorsToWorkPlan SET IsDeleted = 1 WHERE OrderWorkPlanId = @Wp2 AND IsDeleted = 0;
    INSERT dbo.CarsToOrder (CarId, OrderWorkPlanId, AssignDate, AssignQuater0, CreatedDate, IsDeleted)
    VALUES (@CarC, @Wp2, @D3, 1, SYSUTCDATETIME(), 0);
    INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId, CreatedDate, IsDeleted)
    VALUES (@Wp2, @Cal, @D3, NULL, @CarC, SYSUTCDATETIME(), 0), (@Wp, @Cal, @D0, NULL, NULL, SYSUTCDATETIME(), 0);
    EXEC dbo.AssignCarToOrder @CarID = @CarB, @OrderNumber = @Order, @Date = @D3, @QuartersOfDay = N'1', @LoggedInUserEmail = @Email;
    SELECT @N = COUNT(*) FROM dbo.CalibratorsToWorkPlan WHERE OrderWorkPlanId = @Wp AND IsDeleted = 0 AND CalibratorId = @Cal AND AssigmentDate = @D3;
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = '2030-03-17', @DateTo = '2030-03-22',
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail, @ScopeToLoggedInUser = 1;
    DECLARE @ThisListed BIT = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    DECLARE @OtherListed BIT = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp2), 1, 0);
    INSERT @Out VALUES (N'12 busy on another order''s car: not taken, not in their diary for this order', N'0 rows on D3; this 0, other 1',
        CONCAT(@N, N' rows on D3; this ', @ThisListed, N', other ', @OtherListed),
        IIF(@N = 0 AND @ThisListed = 0 AND @OtherListed = 1, N'PASS', N'FAIL'));

    /* 13. (MBA-1046, PR #136) taken off a car-day that is then kept empty: the calibrator stays
           on the order with no car, and their diary no longer lists that car-day. */
    EXEC dbo.AssignCalibratorsToOrder @OrderNumber = @Order, @StartDate = @D1, @CalibratorIDs = N'', @Note = NULL, @CarId = @CarA, @LoggedInUserEmail = @Email, @ReplaceCalibrators = 1;
    DECLARE @KeptA INT = (SELECT COUNT(*) FROM dbo.CarsToOrder WHERE OrderWorkPlanId = @Wp AND CarId = @CarA AND AssignDate = @D1 AND IsDeleted = 0);
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 50, @DateFrom = '2030-03-03', @DateTo = '2030-03-08',
        @OrderBy = N'WorkPlanOpenDate', @OrderByAsc = 1, @Page = N'external-orders', @LoggedInUserEmail = @CalEmail, @ScopeToLoggedInUser = 1;
    DECLARE @Listed13 BIT = IIF(EXISTS (SELECT 1 FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp), 1, 0);
    INSERT @Out VALUES (N'13 taken off a car-day that is kept: not in their diary for that week', N'car-day kept 1, listed 0',
        CONCAT(N'car-day kept ', @KeptA, N', listed ', @Listed13), IIF(@KeptA = 1 AND @Listed13 = 0, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    SET @Err = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE(), N' (line ', ERROR_LINE(), N')'), 400);
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;

IF @Err IS NOT NULL
    INSERT @Out VALUES (N'run', N'no error', @Err, N'FAIL');

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
