-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.RefreshCustomerContactActiveFromPriority                                       MBA-1085
    ---------------------------------------------------------------------------------------------
    Brings ONE address's contact rows in line with Priority's PHONEBOOK.INACTIVE, right before a
    sign-in code is issued, so a contact deactivated in Priority a minute ago cannot sign in while
    the 5-minute sync (stg.SyncCustomerContactsActiveFromPriority) has not run yet.

    WHY A PROCEDURE OF ITS OWN (MBA-1085 review)
    --------------------------------------------
    The first version did this inside dbo.CreateCustomerPortalOtp, before everything else. The
    linked servers have no query timeout of their own and the server-wide remote query timeout is
    600 s, so a slow or hanging Priority would have held up EVERY sign-in, including customers the
    mirror already knows, until the API's 30 s command timeout failed it. Out here, the portal API
    calls it under a short timeout of its own (CustomerPortal:PriorityCheckTimeoutSeconds) and goes
    on to dbo.CreateCustomerPortalOtp with the mirror alone if it times out or fails. A refresh that
    is cut off rolls back (XACT_ABORT) and changes nothing.

    WHAT IT DOES
    ------------
      * Skips Priority entirely when the address already has @MaxPerWindow codes in the window:
        the code request will be refused anyway, and repeated requests must not each cost a
        Priority round trip.
      * Reads this address's PHONEBOOK rows and writes IsActive on the matching mirror rows, matched
        as the contact sync matches them: PHONE = CustomerContactIdFromSource and the source of the
        customer whose CustomerIdFromSource = CUST. Deleted rows are left alone.
      * Revokes the portal sessions of the address(es) on the rows it deactivated - read from the
        rows themselves, so if Priority has moved the contact to this address and the mirror still
        holds the old one, it is the OLD address that loses its sessions (review finding).

    Returns one row: Status 'Refreshed' | 'NoChange' | 'NotInPriority' | 'RateLimited' |
    'Unreachable', RowsUpdated, EmailsRevoked.

    TEST HOOK: when the caller has created #PhonebookFixture (PHONE INT, CUST INT, EMAIL
    NVARCHAR(100), INACTIVE NVARCHAR(10)), it is read instead of Priority, so the logic can be
    tested on a database with no Priority link. Nothing in production creates that table.
*/
CREATE OR ALTER PROCEDURE dbo.RefreshCustomerContactActiveFromPriority
    @Email         NVARCHAR(100),
    @MaxPerWindow  INT = 5,
    @WindowSeconds INT = 900
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @NormalizedEmail NVARCHAR(100) = LOWER(LTRIM(RTRIM(@Email)));
    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Updated INT = 0, @Revoked INT = 0;

    IF NULLIF(@NormalizedEmail, N'') IS NULL
    BEGIN
        SELECT CAST(N'NotInPriority' AS NVARCHAR(20)) AS Status, 0 AS RowsUpdated, 0 AS EmailsRevoked;
        RETURN;
    END

    IF (SELECT COUNT(*) FROM dbo.CustomerPortalOtp AS o
        WHERE o.Email = @NormalizedEmail
          AND o.CreatedAt > DATEADD(SECOND, -@WindowSeconds, @Now)) >= @MaxPerWindow
    BEGIN
        SELECT CAST(N'RateLimited' AS NVARCHAR(20)) AS Status, 0 AS RowsUpdated, 0 AS EmailsRevoked;
        RETURN;
    END

    CREATE TABLE #PriorityContacts
        (PHONE INT, CUST INT, NAME NVARCHAR(100) COLLATE DATABASE_DEFAULT, PHONENUM NVARCHAR(50) COLLATE DATABASE_DEFAULT,
         INACTIVE NVARCHAR(10) COLLATE DATABASE_DEFAULT);

    IF OBJECT_ID('tempdb..#PhonebookFixture') IS NOT NULL
    BEGIN
        INSERT INTO #PriorityContacts (PHONE, CUST, INACTIVE)
        SELECT f.PHONE, f.CUST, f.INACTIVE
        FROM #PhonebookFixture AS f
        WHERE LOWER(LTRIM(RTRIM(f.EMAIL))) COLLATE DATABASE_DEFAULT = @NormalizedEmail;
    END
    ELSE
    BEGIN
        BEGIN TRY
            INSERT INTO #PriorityContacts (PHONE, CUST, NAME, PHONENUM, INACTIVE)
            EXEC dbo.GetPriorityContactsByEmail @Email = @NormalizedEmail;
        END TRY
        BEGIN CATCH
            SELECT CAST(N'Unreachable' AS NVARCHAR(20)) AS Status, 0 AS RowsUpdated, 0 AS EmailsRevoked;
            RETURN;
        END CATCH
    END

    IF NOT EXISTS (SELECT 1 FROM #PriorityContacts)
    BEGIN
        SELECT CAST(N'NotInPriority' AS NVARCHAR(20)) AS Status, 0 AS RowsUpdated, 0 AS EmailsRevoked;
        RETURN;
    END

    CREATE TABLE #Changed (OldEmail NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL, NewIsActive BIT NOT NULL);
    CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);

    BEGIN TRANSACTION;

        UPDATE cc
        SET cc.IsActive     = CASE WHEN p.INACTIVE = N'Y' THEN 0 ELSE 1 END,
            cc.UpdatedDate  = SYSUTCDATETIME(),
            cc.UpdateUserID = 0
        OUTPUT LOWER(LTRIM(RTRIM(deleted.CustomerContactEmail))), inserted.IsActive
        INTO #Changed (OldEmail, NewIsActive)
        FROM dbo.CustomerContacts AS cc
        INNER JOIN dbo.Customers AS c
                ON c.CustomerId = cc.CustomerId
        INNER JOIN #PriorityContacts AS p
                ON p.PHONE = cc.CustomerContactIdFromSource
               AND p.CUST  = c.CustomerIdFromSource
               AND cc.SourceId = c.SourceId
        WHERE cc.IsDeleted = 0
          AND cc.IsActive <> CASE WHEN p.INACTIVE = N'Y' THEN 0 ELSE 1 END;

        SET @Updated = @@ROWCOUNT;

        INSERT INTO #PortalRevokeCandidates (Email)
        SELECT DISTINCT ch.OldEmail FROM #Changed AS ch WHERE ch.NewIsActive = 0 AND ch.OldEmail IS NOT NULL;

        IF @@ROWCOUNT > 0
            EXEC dbo.RevokeCustomerPortalAccess @Reason = N'SignIn', @Revoked = @Revoked OUTPUT;

    COMMIT TRANSACTION;

    SELECT CAST(CASE WHEN @Updated > 0 THEN N'Refreshed' ELSE N'NoChange' END AS NVARCHAR(20)) AS Status,
           @Updated AS RowsUpdated,
           ISNULL(@Revoked, 0) AS EmailsRevoked;
END
GO
