/*
    Tests for the company (source) filter of dbo.GetWorkPlanData                         MBA-927
        dbo.GetSourceFilterByEmail  (IsSuperAdmin)
        dbo.GetWorkPlanData         (deny when the caller or the caller's company is unknown)
    ---------------------------------------------------------------------------------------------
    SE PHARMA's orders (SourceId 2) are for SuperAdmin and SE PHARMA staff only. Before MBA-927 an
    unknown company resolved to NULL, the value SuperAdmin gets, and the procedure skipped the filter.

    Creates five throwaway users inside a transaction that is rolled back at the end, so the file
    leaves the database as it found it:
        SuperAdmin                             -> both companies                         (1)
        staff @mba.co.il                       -> MABA only                              (2)
        staff @sepharma.co.il                  -> SE PHARMA only                         (3)
        staff on an outside domain, Users.SourceId = 1 -> MABA only                      (4)
        staff on an outside domain, no SourceId -> 51271, no rows                        (5)
        no e-mail                              -> 51270                                  (6)
        an e-mail that matches no user         -> 51270                                  (7)
    The error cases run last: they are the ones that could leave the transaction uncommittable.

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkPlanSourceFilter inserts users inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

/* GetWorkPlanData's 33 columns, all as text, as in Test-WorkDiaryCarDays.sql. */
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

DECLARE @AdminRole INT = (SELECT UserRoleId FROM dbo.UserRoles WHERE UserRoleName = N'SuperAdmin');
DECLARE @StaffRole INT = (SELECT UserRoleId FROM dbo.UserRoles WHERE UserRoleName = N'Coordinator');

/* The page with no date window, so both companies have rows in it on STAGE. */
DECLARE @Page NVARCHAR(100) = N'internal-orders';

IF @AdminRole IS NULL OR @StaffRole IS NULL
   OR NOT EXISTS (SELECT 1 FROM dbo.OrderWorkPlans WHERE SourceId = 1)
   OR NOT EXISTS (SELECT 1 FROM dbo.OrderWorkPlans WHERE SourceId = 2)
BEGIN
    INSERT @Out VALUES (N'fixtures', N'SuperAdmin and Coordinator roles, orders of both companies', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Admin NVARCHAR(100)   = N'mba927-admin@example.invalid',
        @Maba NVARCHAR(100)    = N'mba927-staff@mba.co.il',
        @SePharma NVARCHAR(100) = N'mba927-staff@sepharma.co.il',
        @SubSet NVARCHAR(100)  = N'mba927-subcontractor@example.invalid',
        @Unknown NVARCHAR(100) = N'mba927-unknown@example.invalid';
DECLARE @S1 INT, @S2 INT, @Err INT, @Msg NVARCHAR(400);

BEGIN TRANSACTION;
BEGIN TRY
    INSERT dbo.Users (FirstName, LastName, Email, IsActive, UserRoleId, SourceId) VALUES
        (N'MBA927', N'admin',         @Admin,    1, @AdminRole, NULL),
        (N'MBA927', N'maba',          @Maba,     1, @StaffRole, NULL),
        (N'MBA927', N'sepharma',      @SePharma, 1, @StaffRole, NULL),
        (N'MBA927', N'subcontractor', @SubSet,   1, @StaffRole, 1),
        (N'MBA927', N'unknown',       @Unknown,  1, @StaffRole, NULL);

    /* 1 SuperAdmin */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @Admin;
    SELECT @S1 = SUM(IIF(wp.SourceId = 1, 1, 0)), @S2 = SUM(IIF(wp.SourceId = 2, 1, 0))
    FROM #WP AS w JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT);
    INSERT @Out VALUES (N'1 SuperAdmin sees both companies', N'MABA > 0, SE PHARMA > 0',
        CONCAT(N'MABA ', ISNULL(@S1, 0), N', SE PHARMA ', ISNULL(@S2, 0)),
        IIF(@S1 > 0 AND @S2 > 0, N'PASS', N'FAIL'));

    /* 2 MABA staff */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @Maba;
    SELECT @S1 = SUM(IIF(wp.SourceId = 1, 1, 0)), @S2 = SUM(IIF(wp.SourceId = 2, 1, 0))
    FROM #WP AS w JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT);
    INSERT @Out VALUES (N'2 staff on mba.co.il sees MABA only', N'MABA > 0, SE PHARMA 0',
        CONCAT(N'MABA ', ISNULL(@S1, 0), N', SE PHARMA ', ISNULL(@S2, 0)),
        IIF(@S1 > 0 AND ISNULL(@S2, 0) = 0, N'PASS', N'FAIL'));

    /* 3 SE PHARMA staff */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @SePharma;
    SELECT @S1 = SUM(IIF(wp.SourceId = 1, 1, 0)), @S2 = SUM(IIF(wp.SourceId = 2, 1, 0))
    FROM #WP AS w JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT);
    INSERT @Out VALUES (N'3 staff on sepharma.co.il sees SE PHARMA only', N'MABA 0, SE PHARMA > 0',
        CONCAT(N'MABA ', ISNULL(@S1, 0), N', SE PHARMA ', ISNULL(@S2, 0)),
        IIF(ISNULL(@S1, 0) = 0 AND @S2 > 0, N'PASS', N'FAIL'));

    /* 4 outside domain, company set on the user */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @SubSet;
    SELECT @S1 = SUM(IIF(wp.SourceId = 1, 1, 0)), @S2 = SUM(IIF(wp.SourceId = 2, 1, 0))
    FROM #WP AS w JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT);
    INSERT @Out VALUES (N'4 outside domain with Users.SourceId = 1 sees MABA only', N'MABA > 0, SE PHARMA 0',
        CONCAT(N'MABA ', ISNULL(@S1, 0), N', SE PHARMA ', ISNULL(@S2, 0)),
        IIF(@S1 > 0 AND ISNULL(@S2, 0) = 0, N'PASS', N'FAIL'));

    /* 5 outside domain, no company */
    SELECT @Err = NULL, @Msg = NULL;
    BEGIN TRY
        EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page, @LoggedInUserEmail = @Unknown;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'5 outside domain with no company is denied', N'51271',
        CONCAT(ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), N' ', @Msg), IIF(@Err = 51271, N'PASS', N'FAIL'));

    /* 6 no e-mail */
    SELECT @Err = NULL, @Msg = NULL;
    BEGIN TRY
        EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'6 no e-mail is denied', N'51270',
        CONCAT(ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), N' ', @Msg), IIF(@Err = 51270, N'PASS', N'FAIL'));

    /* 7 an e-mail of no user */
    SELECT @Err = NULL, @Msg = NULL;
    BEGIN TRY
        EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page, @LoggedInUserEmail = N'mba927-nobody@example.invalid';
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'7 an e-mail that matches no user is denied', N'51270',
        CONCAT(ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), N' ', @Msg), IIF(@Err = 51270, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE()), N'FAIL');
END CATCH

IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
