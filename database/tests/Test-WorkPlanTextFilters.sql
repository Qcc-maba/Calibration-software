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
    internal order. Each filtered column gets its own marker with an apostrophe, so a filter bound
    to the wrong column misses the order.
        1  each text filter, given its own marker, finds the marked order              (9 rows)
        2  @WorkPlanOpenDate (now a typed parameter) finds only the marked order (fixed date)
        3  an order with no confirmation status reads the 'New' status name (or '' without one)
        4  ' OR 1=1 -- in @ClientName is text: no rows, not every row
        5  an @OrderBy carrying a statement runs nothing and still returns rows
        6  @OrderBy [wp].[OrderWorkPlanId], a column the procedure does not return (DeviceModel),
           the special sorts and a blank value all run
        7  an @Page with a line break and a statement runs nothing

    An error inside INSERT ... EXEC dooms the transaction (XACT_STATE() = -1), after which even a
    table-variable insert is refused. Every CATCH therefore keeps the error in @Fatal and jumps to
    Done, which rolls back first and reports it as a FAIL row.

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

/* Each filter's search text. The column holds 'MBA1121 ' + this text, and no other marked column
   holds it, so a filter bound to the wrong column misses the order. Apostrophes on purpose: each
   one broke the old pasted SQL. GlobalSearch reads the customer name; ProducedIn and
   DeviceManufacturer read the same column. Lengths fit the columns (PartName is 22). */
DECLARE @Filters TABLE (Seq INT IDENTITY, ParamName SYSNAME, SearchText NVARCHAR(50));
INSERT @Filters (ParamName, SearchText) VALUES
    (N'ClientName',         N'cust צ''א'),
    (N'Location',           N'addr צ''ד'),
    (N'ProductType',        N'part צ''ב'),
    (N'ProducedIn',         N'O''Brien צ''ק'),
    (N'DeviceModel',        N'model צ''ג'),
    (N'DeviceNumber',       N'SN''1121'),
    (N'DeviceManufacturer', N'O''Brien צ''ק'),
    (N'GlobalSearch',       N'cust צ''א'),
    (N'Notes',              N'note צ''ק');
DECLARE @Mark NVARCHAR(10) = N'MBA1121 ';

DECLARE @Err INT, @Msg NVARCHAR(400), @Rows INT, @Hit INT, @Fatal NVARCHAR(600);
DECLARE @Wp INT, @OdId INT, @ItemId INT, @CustomerId INT, @SiteId INT, @OpenDate DATETIME2(0);
DECLARE @Name SYSNAME, @Text NVARCHAR(50), @Call NVARCHAR(400), @Failed NVARCHAR(1000);
DECLARE @StatusDefault NVARCHAR(50), @StatusRead NVARCHAR(MAX);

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

    /* An internal order the page lists, with a customer and a live device to mark. */
    DELETE #WP;
    INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, @LoggedInUserEmail = @Admin;

    SELECT TOP (1) @Wp = od.OrderWorkPlanId, @OdId = itm.OrderDetailId, @ItemId = itm.OrderDetailsItemId,
                   @CustomerId = wp.CustomerId, @SiteId = od.CustomerSiteId
    FROM #WP AS w
    JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = CAST(w.OrderWorkPlanId AS INT) AND wp.CustomerId IS NOT NULL
    JOIN dbo.Customers AS c ON c.CustomerId = wp.CustomerId
    JOIN dbo.OrderDetails AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId AND od.IsInHouse = 1
    JOIN dbo.OrderDetailsItems AS itm ON itm.OrderDetailId = od.OrderDetailId AND ISNULL(itm.IsDeleted, 0) = 0
    ORDER BY wp.OrderWorkPlanId, itm.OrderDetailsItemId;

    IF @Wp IS NULL
    BEGIN
        INSERT @Out VALUES (N'fixtures', N'an internal order with a customer and a live device', N'none', N'SKIP');
        GOTO Done;
    END

    UPDATE dbo.Customers SET CustomerName = @Mark + N'cust צ''א', CustomerAddress = @Mark + N'addr צ''ד'
    WHERE CustomerId = @CustomerId;
    IF @SiteId IS NOT NULL   -- a sited line is located by its site address
        UPDATE dbo.CustomerSites SET CustomerSiteAddress = @Mark + N'addr צ''ד' WHERE CustomerSiteId = @SiteId;
    UPDATE dbo.OrderDetails SET PartName = @Mark + N'part צ''ב' WHERE OrderDetailId = @OdId;
    UPDATE dbo.OrderDetailsItems
       SET OrdersDeviceManufacturer = @Mark + N'O''Brien צ''ק', DeviceModel = @Mark + N'model צ''ג', SerialNumber = @Mark + N'SN''1121'
     WHERE OrderDetailId = @OdId AND OrderDetailsItemId = @ItemId;
    /* A fixed open date no real order has (whole seconds, so the typed DATETIME2(0) parameter can
       equal it, and never NULL, which would send no date filter at all); no confirmation status,
       for case 3. */
    SET @OpenDate = '2001-02-03T04:05:06';
    UPDATE dbo.OrderWorkPlans
       SET Notes = @Mark + N'note צ''ק',
           WorkPlanOpenDate = @OpenDate,
           ClientConfirmationStatusId = NULL
     WHERE OrderWorkPlanId = @Wp;

    /* 1 each text filter finds the marked order by its own column. Parameter names come from @Filters only. */
    DECLARE f CURSOR LOCAL FAST_FORWARD FOR SELECT ParamName, SearchText FROM @Filters ORDER BY Seq;
    OPEN f;
    FETCH NEXT FROM f INTO @Name, @Text;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @Err = NULL, @Msg = NULL, @Rows = NULL, @Hit = NULL;
        SET @Call = CONCAT(N'EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page, ',
                           N'@LoggedInUserEmail = @Admin, @', @Name, N' = @Value;');
        BEGIN TRY
            DELETE #WP;
            INSERT #WP EXEC sys.sp_executesql @Call,
                N'@Page NVARCHAR(100), @Admin NVARCHAR(100), @Value NVARCHAR(50)',
                @Page = @Page, @Admin = @Admin, @Value = @Text;
            SELECT @Rows = COUNT(*), @Hit = SUM(IIF(CAST(OrderWorkPlanId AS INT) = @Wp, 1, 0)) FROM #WP;
        END TRY
        BEGIN CATCH
            SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
            IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'1 @', @Name, N': ', @Err, N' ', @Msg); GOTO Done; END
        END CATCH
        INSERT @Out VALUES (CONCAT(N'1 @', @Name, N' finds the marked order'), CONCAT(N'order ', @Wp, N' listed'),
            ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows, N', marked order ', ISNULL(@Hit, 0))),
            IIF(@Err IS NULL AND @Hit = 1, N'PASS', N'FAIL'));
        FETCH NEXT FROM f INTO @Name, @Text;
    END
    CLOSE f; DEALLOCATE f;

    /* 2 the open date, now bound as DATETIME2(0) rather than pasted as text */
    SELECT @Err = NULL, @Msg = NULL, @Rows = NULL, @Hit = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @WorkPlanOpenDate = @OpenDate;
        SELECT @Rows = COUNT(*), @Hit = SUM(IIF(CAST(OrderWorkPlanId AS INT) = @Wp, 1, 0)) FROM #WP;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'2 @WorkPlanOpenDate: ', @Err, N' ', @Msg); GOTO Done; END
    END CATCH
    INSERT @Out VALUES (N'2 @WorkPlanOpenDate finds only the marked order', CONCAT(N'order ', @Wp, N' only'),
        ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows, N', marked order ', ISNULL(@Hit, 0))),
        IIF(@Err IS NULL AND @Hit = 1 AND @Rows = 1, N'PASS', N'FAIL'));

    /* 3 the status-name default, now a bound parameter in the select list. Same lookup as the
       procedure; '' when the database has no New status, as before. */
    SELECT @StatusDefault = s.StatusDescriptionENG
    FROM dbo.StatusesCategories AS c
    JOIN dbo.Statuses AS s ON c.StatusCategoryId = s.StatusCategoryId
    WHERE c.StatusDescriptionENG = N'ClientConfirmationStatus' AND s.StatusDescriptionENG = N'New';
    SELECT @Err = NULL, @Msg = NULL, @StatusRead = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @Notes = N'note צ''ק';
        SELECT @StatusRead = ClientConfirmationStatus FROM #WP WHERE CAST(OrderWorkPlanId AS INT) = @Wp;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'3 status default: ', @Err, N' ', @Msg); GOTO Done; END
    END CATCH
    INSERT @Out VALUES (N'3 no confirmation status reads the default name', CONCAT(N'''', ISNULL(@StatusDefault, N''), N''''),
        ISNULL(CONCAT(@Err, N' ', @Msg), ISNULL(N'''' + @StatusRead + N'''', N'NULL')),
        IIF(@Err IS NULL AND @StatusRead = ISNULL(@StatusDefault, N''), N'PASS', N'FAIL'));

    /* 4 a value that used to close the quote and drop the filter */
    SELECT @Err = NULL, @Msg = NULL, @Rows = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 100000, @Page = @Page,
            @LoggedInUserEmail = @Admin, @ClientName = N''' OR 1=1 --';
        SELECT @Rows = COUNT(*) FROM #WP;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'4 OR 1=1: ', @Err, N' ', @Msg); GOTO Done; END
    END CATCH
    INSERT @Out VALUES (N'4 '' OR 1=1 -- in @ClientName matches nothing', N'no error, 0 rows',
        ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows)), IIF(@Err IS NULL AND @Rows = 0, N'PASS', N'FAIL'));

    /* 5 a statement in @OrderBy */
    SELECT @Err = NULL, @Msg = NULL, @Rows = NULL;
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @Page,
            @LoggedInUserEmail = @Admin, @OrderBy = N'ClientName; THROW 50999, ''MBA-1121 injected'', 1; --';
        SELECT @Rows = COUNT(*) FROM #WP;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'5 @OrderBy statement: ', @Err, N' ', @Msg); GOTO Done; END
    END CATCH
    INSERT @Out VALUES (N'5 a statement in @OrderBy runs nothing', N'no error, rows > 0',
        ISNULL(CONCAT(@Err, N' ', @Msg), CONCAT(N'rows ', @Rows)), IIF(@Err IS NULL AND @Rows > 0, N'PASS', N'FAIL'));

    /* 6 sort names that must keep working, or fall back instead of failing */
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
            IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'6 sort names: ', @Failed); GOTO Done; END
        END CATCH
        FETCH NEXT FROM s INTO @Name;
    END
    CLOSE s; DEALLOCATE s;
    INSERT @Out VALUES (N'6 sort names: key, bracketed, unknown, special, blank', N'no error',
        ISNULL(@Failed, N'no error'), IIF(@Failed IS NULL, N'PASS', N'FAIL'));

    /* 7 a line break and a statement in @Page */
    SELECT @Err = NULL, @Msg = NULL;
    DECLARE @BadPage NVARCHAR(100) = CONCAT(N'internal-orders', NCHAR(13), NCHAR(10), N'THROW 50998, ''MBA-1121 injected'', 1;', NCHAR(10), N'--');
    BEGIN TRY
        DELETE #WP;
        INSERT #WP EXEC dbo.GetWorkPlanData @PageNumber = 1, @RowsOfPage = 10, @Page = @BadPage, @LoggedInUserEmail = @Admin;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF XACT_STATE() = -1 BEGIN SET @Fatal = CONCAT(N'7 @Page line break: ', @Err, N' ', @Msg); GOTO Done; END
    END CATCH
    INSERT @Out VALUES (N'7 a line break and a statement in @Page run nothing', N'no error',
        ISNULL(CONCAT(@Err, N' ', @Msg), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL'));
END TRY
BEGIN CATCH
    /* Kept in a variable: in a doomed transaction even the table-variable insert is refused. */
    SET @Fatal = CONCAT(N'unexpected error: ', ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH

Done:
IF CURSOR_STATUS(N'local', N'f') > -3 DEALLOCATE f;
IF CURSOR_STATUS(N'local', N's') > -3 DEALLOCATE s;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
IF @Fatal IS NOT NULL
    INSERT @Out VALUES (N'stopped: the transaction could not continue', N'none', LEFT(@Fatal, 400), N'FAIL');

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
