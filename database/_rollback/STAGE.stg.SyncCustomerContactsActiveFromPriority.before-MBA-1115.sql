SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/*
    stg.SyncCustomerContactsActiveFromPriority                                         MBA-1085
    ---------------------------------------------------------------------------------------------
    Keeps dbo.CustomerContacts.IsActive equal to Priority's PHONEBOOK.INACTIVE, every 5 minutes,
    so a contact deactivated in Priority loses the customer portal within minutes.

    WHY THIS EXISTS (measured 2026-12-20)
    -------------------------------------
    The flag never reached us. Priority had 9,183 inactive PHONEBOOK rows (514 e-mail addresses
    inactive on every row); PROD CustomerContacts had 0 inactive rows of 60,393, STAGE 6.
      * The hourly SSIS load refills stg.stg_CustomerContacts with ~2,500 primary contacts and an
        EMPTY IsActive. stg.MergeCustomersContactsData read empty as active, so every hour it
        re-activated those rows (15 primary contacts are inactive in Priority). Fixed in the merge
        by MBA-1085: empty now keeps the current value.
      * stg.LoadCustomerContactsFromPriority (MBA-922) carries the flag correctly but was only ever
        run by hand, and it rewrites a shared staging table the SSIS load also empties.

    WHAT IT DOES
    ------------
    Reads PHONE, CUST, INACTIVE for every PHONEBOOK row (the whole read takes ~0.4 s), and writes
    IsActive only on rows where it differs. Normally that is zero rows. Nothing else on the row is
    touched, the shared staging table is not used, and no row is ever inserted or deleted.

    Rows are matched exactly as the MBA-922 loader + merge match them: PHONE =
    CustomerContactIdFromSource, and SourceId = the source of the customer whose
    CustomerIdFromSource = CUST. Rows with no Priority id (added by hand, e.g. test contacts) are
    never touched.

    When an e-mail is left with no active contact row, dbo.RevokeCustomerPortalAccess records it:
    sessions issued before that moment are refused from then on, even after a reactivation.

    SAFETY
    ------
    @MaxChanges (default 500) refuses an @Apply run that would change more rows than that. A
    5-minute job should only ever see a handful; a mass change means something upstream is wrong
    (a restored test copy, a bad import) and must be looked at, not applied. The first run on a
    server, which catches up the backlog (~9,000 rows on PROD), is done by hand with
    @MaxChanges = NULL after reading the dry run.

    @Apply = 0 (default) reports and lists what would change, and writes nothing.
    Idempotent: a second run reports zero.

    Linked server: the Priority server comes from dbo.PriorityLinkedServer (MBA-1028), so STAGE
    reads priority-test and PROD reads live Priority with the same file.

    Deleted contact rows (IsDeleted = 1) are left alone: they are nobody's portal identity.

    TEST HOOK: when the caller has created #PhonebookFixture (PHONE INT, CUST INT, EMAIL
    NVARCHAR(100), INACTIVE NVARCHAR(10)), its rows are read INSTEAD of Priority, so the logic can
    be tested on a database with no Priority link (database/tests/Test-CustomerPortalInactive.sql).
    Nothing in production creates that table.
*/
CREATE OR ALTER PROCEDURE stg.SyncCustomerContactsActiveFromPriority
    @Apply      BIT = 0,
    @MaxChanges INT = 500
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    CREATE TABLE #Raw
    (
        PHONE    INT NULL,
        CUST     INT NULL,
        INACTIVE NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL
    );

    IF OBJECT_ID('tempdb..#PhonebookFixture') IS NOT NULL
    BEGIN
        /* Test hook (see header): the caller's rows stand in for Priority. */
        INSERT INTO #Raw (PHONE, CUST, INACTIVE)
        SELECT f.PHONE, f.CUST, f.INACTIVE FROM #PhonebookFixture AS f;
    END
    ELSE
    BEGIN
        DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
        EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'
            SELECT PHONE, CUST, INACTIVE = LTRIM(RTRIM(ISNULL(INACTIVE, '''')))
            FROM amaba.dbo.PHONEBOOK
            WHERE CUST > 0';
        SET @Sql = N'SELECT PHONE, CUST, INACTIVE FROM ' + @Oq;
        INSERT INTO #Raw (PHONE, CUST, INACTIVE)
        EXEC sys.sp_executesql @Sql;
    END

    /* PHONE is PHONEBOOK's key (53,850 rows, 53,850 distinct on 2026-12-20). */
    SELECT DISTINCT
           r.PHONE,
           r.CUST,
           CAST(CASE WHEN r.INACTIVE = N'Y' THEN 0 ELSE 1 END AS BIT) AS IsActive
    INTO #PB
    FROM #Raw AS r
    WHERE r.PHONE IS NOT NULL;

    /* Every contact row whose flag differs from Priority's. */
    SELECT DISTINCT
           cc.CustomerContactId,
           cc.CustomerId,
           cc.CustomerContactIdFromSource AS PHONE,
           p.CUST,
           cc.EmailNormalized             AS Email,
           cc.IsActive                    AS OldActive,
           p.IsActive                     AS NewActive
    INTO #Chg
    FROM #PB AS p
    INNER JOIN dbo.Customers AS c
            ON c.CustomerIdFromSource = p.CUST
    INNER JOIN dbo.CustomerContacts AS cc
            ON cc.CustomerContactIdFromSource = p.PHONE
           AND cc.SourceId = c.SourceId
    WHERE cc.IsDeleted = 0   /* MBA-1085 review: deleted rows are nobody's identity and must not trip @MaxChanges */
      AND cc.IsActive <> p.IsActive;

    DECLARE @Changes INT = (SELECT COUNT(*) FROM #Chg);

    /* E-mails that would be left with no active, undeleted row: the ones that lose the portal. */
    SELECT DISTINCT ch.Email
    INTO #Losing
    FROM #Chg AS ch
    WHERE ch.NewActive = 0
      AND ch.Email IS NOT NULL
      AND ch.Email <> N''
      AND NOT EXISTS (
            SELECT 1
            FROM dbo.CustomerContacts AS o
            LEFT JOIN #Chg AS x
                   ON x.CustomerContactId = o.CustomerContactId
                  AND x.CustomerId = o.CustomerId
            WHERE o.EmailNormalized = ch.Email
              AND o.IsDeleted = 0
              AND ISNULL(x.NewActive, o.IsActive) = 1);

    SELECT (SELECT COUNT(*) FROM #PB)                              AS PhonebookRows,
           (SELECT COUNT(*) FROM #PB WHERE IsActive = 0)           AS PhonebookInactive,
           (SELECT COUNT(*) FROM #Chg WHERE NewActive = 0)         AS WouldDeactivate,
           (SELECT COUNT(*) FROM #Chg WHERE NewActive = 1)         AS WouldReactivate,
           (SELECT COUNT(*) FROM #Losing)                          AS EmailsLosingAccess,
           @MaxChanges                                             AS MaxChanges;

    IF @Apply = 0
    BEGIN
        SELECT TOP (50) ch.CustomerContactId, ch.PHONE, ch.CUST, ch.OldActive, ch.NewActive,
               CAST(CASE WHEN l.Email IS NULL THEN 0 ELSE 1 END AS BIT) AS LosesPortal
        FROM #Chg AS ch
        LEFT JOIN #Losing AS l ON l.Email = ch.Email
        ORDER BY ch.NewActive, ch.CustomerContactId;
        RETURN;
    END

    IF @MaxChanges IS NOT NULL AND @Changes > @MaxChanges
    BEGIN
        DECLARE @Msg NVARCHAR(400) = CONCAT(
            N'stg.SyncCustomerContactsActiveFromPriority: ', @Changes,
            N' rows would change, over @MaxChanges = ', @MaxChanges,
            N'. Nothing was written. Read the dry run (@Apply = 0); if the change is right, run once by hand with @MaxChanges = NULL.');
        THROW 51086, @Msg, 1;
    END

    DECLARE @Updated INT, @Revoked INT;

    CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);

    BEGIN TRANSACTION;

        UPDATE cc
        SET cc.IsActive     = ch.NewActive,
            cc.UpdatedDate  = GETDATE(),
            cc.UpdateUserID = 0
        FROM dbo.CustomerContacts AS cc
        INNER JOIN #Chg AS ch
                ON ch.CustomerContactId = cc.CustomerContactId
               AND ch.CustomerId = cc.CustomerId
        WHERE cc.IsActive <> ch.NewActive;   /* re-checked: the row may have moved since the read */

        SET @Updated = @@ROWCOUNT;

        INSERT INTO #PortalRevokeCandidates (Email)
        SELECT DISTINCT ch.Email FROM #Chg AS ch WHERE ch.NewActive = 0 AND ch.Email IS NOT NULL;

        EXEC dbo.RevokeCustomerPortalAccess @Reason = N'Sync', @Revoked = @Revoked OUTPUT;

    COMMIT TRANSACTION;

    SELECT @Updated AS RowsUpdated, @Revoked AS EmailsRevoked;
END

GO
