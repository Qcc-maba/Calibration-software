/*
    Tests for the text filters, the sort column and the page name of dbo.GetWorkPlanData   MBA-1121
    ---------------------------------------------------------------------------------------------
    Before MBA-1121 the procedure pasted the caller's text into its dynamic SQL:
      - the text filters between quotes, so an apostrophe failed with a syntax error and a crafted
        value ran as SQL;
      - @DeviceManufacturer against an alias (dm) the query never joined, so it always failed;
      - @OrderBy into the ORDER BY unchecked;
      - @Page into two commented-out lines, where a line break ended the comment.

    Inside a transaction that is rolled back at the end, so the file leaves the database as it
    found it, it creates a throwaway SuperAdmin (no company filter) and marks one live device of one
    internal order: its manufacturer and the order's notes get text with an apostrophe.
        1  each text filter with an apostrophe runs                                     (9 rows)
        2  @DeviceManufacturer with an apostrophe finds the marked order
        3  @ProducedIn (the same column) finds it too
        4  @Notes with an apostrophe finds the marked order
        5  ' OR 1=1 -- in @ClientName is text: no rows, not every row
        6  an @OrderBy carrying a statement runs nothing and still returns rows
        7  @OrderBy [wp].[OrderWorkPlanId], a column the procedure does not return (DeviceModel),
           and a special sort (Cars) all run
        8  an @Page with a line break and a statement runs nothing

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the fixtures.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-WorkPlanTextFilters writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(80), Actual NVARCHAR(400), Result NVARCHAR(20));

/* GetWorkPlanData's 33 columns, all as text, as in Test-WorkPlanSourceFilter.sql. */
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
/* The page with no date window and the in-house devices, where the manufacturer filter lives. */
DECLARE @Page NVARCHAR(100) = N'internal-orders';
DECLARE @Admin NVARCHAR(100) = N'mba1121-admin@example.invalid';

/* Apostrophes on purpose: each one broke the old pasted SQL. */
DECLARE @Apostrophe NVARCHAR(50)   = N'צ''ק',
        @Manufacturer NVARCHAR(100) = N'MBA1121 O''Brien צ''ק',
        @NoteText NVARCHAR(255)     = N'MBA1121 note צ''ק';
DECLARE @Err INT, @Msg NVARCHAR(400), @Rows INT, @Hit INT, @Wp INT, @OdId INT, @ItemId INT;
DECLARE @Name SYSNAME, @Call NVARCHAR(400), @Failed NVARCHAR(400);

IF @AdminRole IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'SuperAdmin role', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

BEGIN TRANSACTION;
BEGIN TRY
    INSERT dbo.Users (FirstName, LastName, Email, IsActive, UserRoleId, SourceId)
    VALUES (N'MBA1121', N'admin', @Admin, 1, @AdminRole, NULL);

    /* An internal order the page lists, with a live device to mark. */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @Admin;

    SELECT TOP (1) @Wp = od.OrderWorkPlanId, @OdId = itm.OrderDetailId, @ItemId = itm.OrderDetailsItemId
    FROM #WP AS w
    JOIN dbo.OrderDetails AS od ON od.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT) AND od.IsInHouse = 1
    JOIN dbo.OrderDetailsItems AS itm ON itm.OrderDetailId = od.OrderDetailId AND ISNULL(itm.IsDeleted, 0) = 0
    ORDER BY od.OrderWorkPlanId, itm.OrderDetailsItemId;

    IF @Wp IS NULL
        INSERT @Out VALUES (N'fixtures', N'an internal order with a live device', N'none', N'SKIP');
    ELSE
    BEGIN
        UPDATE dbo.OrderDetailsItems SET OrdersDeviceManufacturer = @Manufacturer
        WHERE OrderDetailId = @OdId AND OrderDetailsItemId = @ItemId;
        UPDATE dbo.OrderWorkPlans SET Notes = @NoteText WHERE OrderWorkPlanId = @Wp;

        /* 1 each text filter with an apostrophe. The parameter names come from this list only. */
        DECLARE f CURSOR LOCAL FAST_FORWARD FOR
            SELECT n FROM (VALUES (N'ClientName'),(N'Location'),(N'ProductType'),(N'ProducedIn'),(N'DeviceModel'),
                                  (N'DeviceNumber'),(N'DeviceManufacturer'),(N'GlobalSearch'),(N'Notes')) AS p (n);
        OPEN f;
        FETCH NEXT FROM f INTO @Name;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT @Err = NULL, @Msg = NULL;
            SET @Call = CONCAT(N'EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page, ',
                               N'@LoggedInUserEmail = @Admin, @', @Name, N' = @Value;');
            BEGIN TRY
                DELETE #WP;
                INSERT #WP EXEC sys.sp_executesql @Call,
                    N'@Page NVARCHAR(100), @Admin NVARCHAR(100), @Value NVARCHAR(50)',
                    @Page = @Page, @Admin = @Admin, @Value = @Apostrophe;
            END TRY
            BEGIN CATCH
                SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
            END CATCH
            INSERT @Out VALUES (CONCAT(N'1 @', @Name, N' with an apostrophe runs'), N'no error',
                ISNULL(CONCAT(@Err, N' ', @Msg), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL'));
            FETCH NEXT FROM f INTO @Name;
        END
        CLOSE f; DEALLOCATE f;

        /* 2 manufacturer (the dialog's field) */
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @DeviceManufacturer = N'O''Brien צ''ק';
        SELECT @Rows = COUNT(*), @Hit = SUM(IIF(CAST(OrderWorkPlanId AS INT) = @Wp, 1, 0)) FROM #WP;
        INSERT @Out VALUES (N'2 @DeviceManufacturer finds the marked order', CONCAT(N'order ', @Wp, N' listed'),
            CONCAT(N'rows ', @Rows, N', marked order ', ISNULL(@Hit, 0)), IIF(@Hit = 1, N'PASS', N'FAIL'));

        /* 3 @ProducedIn filters the same column */
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @ProducedIn = N'O''Brien צ''ק';
        SELECT @Rows = COUNT(*), @Hit = SUM(IIF(CAST(OrderWorkPlanId AS INT) = @Wp, 1, 0)) FROM #WP;
        INSERT @Out VALUES (N'3 @ProducedIn finds the marked order', CONCAT(N'order ', @Wp, N' listed'),
            CONCAT(N'rows ', @Rows, N', marked order ', ISNULL(@Hit, 0)), IIF(@Hit = 1, N'PASS', N'FAIL'));

        /* 4 notes */
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @Notes = N'note צ''ק';
        SELECT @Rows = COUNT(*), @Hit = SUM(IIF(CAST(OrderWorkPlanId AS INT) = @Wp, 1, 0)) FROM #WP;
        INSERT @Out VALUES (N'4 @Notes finds the marked order', CONCAT(N'order ', @Wp, N' listed'),
            CONCAT(N'rows ', @Rows, N', marked order ', ISNULL(@Hit, 0)), IIF(@Hit = 1, N'PASS', N'FAIL'));
    END

    /* 5 a value that used to close the quote and drop the filter */
    SELECT @Err = NULL, @Msg = NULL, @Rows = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @ClientName = N''' OR 1=1 --';
        SELECT @Rows = COUNT(*) FROM #WP;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'5 '' OR 1=1 -- in @ClientName matches nothing', N'no error, 0 rows',
        ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows)), IIF(@Err IS NULL AND @Rows = 0, N'PASS', N'FAIL'));

    /* 6 a statement in @OrderBy */
    SELECT @Err = NULL, @Msg = NULL, @Rows = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page,
            @LoggedInUserEmail = @Admin, @OrderBy = N'ClientName; THROW 50999, ''MBA-1121 injected'', 1; --';
        SELECT @Rows = COUNT(*) FROM #WP;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'6 a statement in @OrderBy runs nothing', N'no error, rows > 0',
        ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows)), IIF(@Err IS NULL AND @Rows > 0, N'PASS', N'FAIL'));

    /* 7 sort names that must keep working, or fall back instead of failing */
    SET @Failed = NULL;
    DECLARE s CURSOR LOCAL FAST_FORWARD FOR
        SELECT n FROM (VALUES (N'[wp].[OrderWorkPlanId]'),(N'wp.OrderWorkPlanId'),(N'[ClientName]'),(N'DeviceModel'),
                              (N'Cars'),(N'Calibrators'),(N'EquipmentNames'),(N'ExpectedReturnDate'),
                              (N'CalibratorMabaNumber'),(N'clientname'),(N'')) AS p (n);
    OPEN s;
    FETCH NEXT FROM s INTO @Name;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            DELETE #WP;
            INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page,
                @LoggedInUserEmail = @Admin, @OrderBy = @Name, @OrderByAsc = 0;
        END TRY
        BEGIN CATCH
            SET @Failed = CONCAT(@Failed, N'[', @Name, N'] ', ERROR_NUMBER(), N' ', LEFT(ERROR_MESSAGE(), 80), N'; ');
        END CATCH
        FETCH NEXT FROM s INTO @Name;
    END
    CLOSE s; DEALLOCATE s;
    INSERT @Out VALUES (N'7 sort names: key, bracketed, unknown, special, blank', N'no error',
        ISNULL(@Failed, N'no error'), IIF(@Failed IS NULL, N'PASS', N'FAIL'));

    /* 8 a line break and a statement in @Page */
    SELECT @Err = NULL, @Msg = NULL;
    BEGIN TRY
        DELETE #WP;
        DECLARE @BadPage NVARCHAR(100) = CONCAT(N'internal-orders', NCHAR(13), NCHAR(10), N'THROW 50998, ''MBA-1121 injected'', 1;', NCHAR(10), N'--');
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @BadPage, @LoggedInUserEmail = @Admin;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    END CATCH
    INSERT @Out VALUES (N'8 a line break and a statement in @Page run nothing', N'no error',
        ISNULL(CONCAT(@Err, N' ', @Msg), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    INSERT @Out VALUES (N'unexpected error', N'none', CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE()), N'FAIL');
END CATCH

IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
