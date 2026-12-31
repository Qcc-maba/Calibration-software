-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    stg.SyncCustomerContactsActiveFromPriority                               MBA-1085, MBA-1115
    ---------------------------------------------------------------------------------------------
    Keeps dbo.CustomerContacts.IsActive equal to Priority's PHONEBOOK.INACTIVE, every 5 minutes,
    so a contact deactivated in Priority loses the customer portal within minutes.

    MBA-1115: also keeps IsPrimary = ORDFLAG and DoNotMail = MBA_NOTMAIL. The hourly SSIS load
    carries neither flag, and since MBA-1115 the merge keeps an empty one, so without this a
    contact marked do-not-mail in Priority later would stay mailable here until someone ran the
    full loader by hand. Same read and same match; the flags have a guard of their own
    (@MaxFlagChanges, error 51087 - see SAFETY). The two flags never revoke portal access - only
    an IsActive change does. A NULL flag in the test fixture means
    "not known" and changes nothing (Priority itself always answers '' or 'Y').
    The name keeps "Active" so the SQL Agent job that calls it needs no change.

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

    MBA-1115 review: the flags have a guard of their own, @MaxFlagChanges (default 500), counted
    separately from IsActive. A bulk ORDFLAG / MBA_NOTMAIL change in Priority must not stop
    deactivations and their session revocation, nor the other way round. Each kind is written
    only if it is within its own limit; when one is refused the other is still written, and the
    procedure then throws (51086 for IsActive, 51087 for the flags) so the job shows the failure.
    When both are refused, nothing is written. Run by hand with the refused limit = NULL after
    reading the dry run.

    @Apply = 0 (default) reports and lists what would change, and writes nothing.
    Idempotent: a second run reports zero.

    Linked server: the Priority server comes from dbo.PriorityLinkedServer (MBA-1028), so STAGE
    reads priority-test and PROD reads live Priority with the same file.

    Deleted contact rows (IsDeleted = 1) are left alone: they are nobody's portal identity.

    TEST HOOK: when the caller has created #PhonebookFixture (PHONE INT, CUST INT, EMAIL
    NVARCHAR(100), INACTIVE NVARCHAR(10), ORDFLAG NVARCHAR(10), NOTMAIL NVARCHAR(10)), its rows
    are read INSTEAD of Priority, so the logic can
    be tested on a database with no Priority link (database/tests/Test-CustomerPortalInactive.sql).
    Nothing in production creates that table.
*/
CREATE OR ALTER PROCEDURE stg.SyncCustomerContactsActiveFromPriority
    @Apply          BIT = 0,
    @MaxChanges     INT = 500,   /* IsActive changes */
    @MaxFlagChanges INT = 500    /* MBA-1115: rows whose IsPrimary or DoNotMail changes */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    CREATE TABLE #Raw
    (
        PHONE    INT NULL,
        CUST     INT NULL,
        INACTIVE NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL,
        ORDFLAG  NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL,   /* MBA-1115 */
        NOTMAIL  NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL    /* MBA-1115 */
    );

    IF OBJECT_ID('tempdb..#PhonebookFixture') IS NOT NULL
    BEGIN
        /* Test hook (see header): the caller's rows stand in for Priority. */
        INSERT INTO #Raw (PHONE, CUST, INACTIVE, ORDFLAG, NOTMAIL)
        SELECT f.PHONE, f.CUST, f.INACTIVE, f.ORDFLAG, f.NOTMAIL FROM #PhonebookFixture AS f;
    END
    ELSE
    BEGIN
        DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
        EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'
            SELECT PHONE, CUST,
                   INACTIVE = LTRIM(RTRIM(ISNULL(INACTIVE, ''''))),
                   ORDFLAG  = LTRIM(RTRIM(ISNULL(ORDFLAG, ''''))),
                   NOTMAIL  = LTRIM(RTRIM(ISNULL(MBA_NOTMAIL, '''')))
            FROM amaba.dbo.PHONEBOOK
            WHERE CUST > 0';
        SET @Sql = N'SELECT PHONE, CUST, INACTIVE, ORDFLAG, NOTMAIL FROM ' + @Oq;
        INSERT INTO #Raw (PHONE, CUST, INACTIVE, ORDFLAG, NOTMAIL)
        EXEC sys.sp_executesql @Sql;
    END

    /* PHONE is PHONEBOOK's key (53,850 rows, 53,850 distinct on 2026-12-20). */
    SELECT DISTINCT
           r.PHONE,
           r.CUST,
           CAST(CASE WHEN r.INACTIVE = N'Y' THEN 0 ELSE 1 END AS BIT) AS IsActive,
           /* MBA-1115: NULL (fixture only) = not known, keeps the row's value */
           CAST(CASE WHEN r.ORDFLAG IS NULL THEN NULL WHEN r.ORDFLAG = N'Y' THEN 1 ELSE 0 END AS BIT) AS IsPrimary,
           CAST(CASE WHEN r.NOTMAIL IS NULL THEN NULL WHEN r.NOTMAIL = N'Y' THEN 1 ELSE 0 END AS BIT) AS DoNotMail
    INTO #PB
    FROM #Raw AS r
    WHERE r.PHONE IS NOT NULL;

    /* Every contact row where any of the three flags differs from Priority's. */
    SELECT DISTINCT
           cc.CustomerContactId,
           cc.CustomerId,
           cc.CustomerContactIdFromSource AS PHONE,
           p.CUST,
           cc.EmailNormalized             AS Email,
           cc.IsActive                    AS OldActive,
           p.IsActive                     AS NewActive,
           cc.IsPrimary                   AS OldPrimary,
           ISNULL(p.IsPrimary, cc.IsPrimary) AS NewPrimary,
           cc.DoNotMail                   AS OldDoNotMail,
           ISNULL(p.DoNotMail, cc.DoNotMail) AS NewDoNotMail
    INTO #Chg
    FROM #PB AS p
    INNER JOIN dbo.Customers AS c
            ON c.CustomerIdFromSource = p.CUST
    INNER JOIN dbo.CustomerContacts AS cc
            ON cc.CustomerContactIdFromSource = p.PHONE
           AND cc.SourceId = c.SourceId
    WHERE cc.IsDeleted = 0   /* MBA-1085 review: deleted rows are nobody's identity and must not trip @MaxChanges */
      AND (   cc.IsActive  <> p.IsActive
           OR cc.IsPrimary <> ISNULL(p.IsPrimary, cc.IsPrimary)
           OR cc.DoNotMail <> ISNULL(p.DoNotMail, cc.DoNotMail));

    DECLARE @Changes       INT = (SELECT COUNT(*) FROM #Chg);
    /* MBA-1115 review: guarded separately, so one kind of mass change cannot block the other. */
    DECLARE @ActiveChanges INT = (SELECT COUNT(*) FROM #Chg WHERE NewActive <> OldActive);
    DECLARE @FlagChanges   INT = (SELECT COUNT(*) FROM #Chg
                                  WHERE NewPrimary <> OldPrimary OR NewDoNotMail <> OldDoNotMail);
    DECLARE @DoActive BIT = CASE WHEN @MaxChanges     IS NULL OR @ActiveChanges <= @MaxChanges     THEN 1 ELSE 0 END;
    DECLARE @DoFlags  BIT = CASE WHEN @MaxFlagChanges IS NULL OR @FlagChanges   <= @MaxFlagChanges THEN 1 ELSE 0 END;

    /* E-mails that would be left with no active, undeleted row: the ones that lose the portal. */
    SELECT DISTINCT ch.Email
    INTO #Losing
    FROM #Chg AS ch
    WHERE ch.NewActive = 0
      AND ch.OldActive = 1   /* MBA-1115: a flag-only change on an inactive row loses nothing */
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
           (SELECT COUNT(*) FROM #Chg WHERE NewActive = 0 AND OldActive = 1) AS WouldDeactivate,
           (SELECT COUNT(*) FROM #Chg WHERE NewActive = 1 AND OldActive = 0) AS WouldReactivate,
           (SELECT COUNT(*) FROM #Losing)                          AS EmailsLosingAccess,
           @MaxChanges                                             AS MaxChanges,
           /* MBA-1115: appended at the end so a reader of the first columns is unaffected */
           (SELECT COUNT(*) FROM #Chg WHERE NewPrimary   <> OldPrimary)   AS WouldChangePrimary,
           (SELECT COUNT(*) FROM #Chg WHERE NewDoNotMail <> OldDoNotMail) AS WouldChangeDoNotMail,
           @Changes                                                AS RowsToChange,
           @MaxFlagChanges                                         AS MaxFlagChanges;

    IF @Apply = 0
    BEGIN
        /* MBA-1115 review: real IsActive changes first (what the operator must read), then
           DoNotMail, then IsPrimary - flag-only rows must not crowd deactivations out of the 50. */
        SELECT TOP (50) ch.CustomerContactId, ch.PHONE, ch.CUST, ch.OldActive, ch.NewActive,
               CAST(CASE WHEN l.Email IS NULL THEN 0 ELSE 1 END AS BIT) AS LosesPortal,
               ch.OldPrimary, ch.NewPrimary, ch.OldDoNotMail, ch.NewDoNotMail
        FROM #Chg AS ch
        LEFT JOIN #Losing AS l ON l.Email = ch.Email
        ORDER BY CASE WHEN ch.NewActive    <> ch.OldActive    THEN 0
                      WHEN ch.NewDoNotMail <> ch.OldDoNotMail THEN 1
                      ELSE 2 END,
                 ch.NewActive, ch.CustomerContactId;
        RETURN;
    END

    DECLARE @Msg NVARCHAR(400);

    /* Both kinds refused (or the only kind there is): write nothing, as before. */
    IF (@DoActive = 0 OR @ActiveChanges = 0) AND (@DoFlags = 0 OR @FlagChanges = 0)
       AND (@DoActive = 0 OR @DoFlags = 0)
    BEGIN
        SET @Msg = CONCAT(
            N'stg.SyncCustomerContactsActiveFromPriority: ', @ActiveChanges, N' IsActive changes (@MaxChanges = ',
            @MaxChanges, N'), ', @FlagChanges, N' flag changes (@MaxFlagChanges = ', @MaxFlagChanges,
            N'). Nothing was written. Read the dry run (@Apply = 0); if the change is right, run once by hand with the refused limit = NULL.');
        IF @DoActive = 0 THROW 51086, @Msg, 1;
        THROW 51087, @Msg, 1;
    END

    DECLARE @Updated INT, @Revoked INT = 0;

    CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);

    BEGIN TRANSACTION;

        /* Each column is written only where its own value changed and its own guard allows it,
           and re-checked against the row as it is now (MBA-1115 review: a flag-only change must
           not write back an IsActive the sign-in refresh changed since the read). */
        UPDATE cc
        SET cc.IsActive     = CASE WHEN @DoActive = 1 AND ch.NewActive    <> ch.OldActive    THEN ch.NewActive    ELSE cc.IsActive  END,
            cc.IsPrimary    = CASE WHEN @DoFlags  = 1 AND ch.NewPrimary   <> ch.OldPrimary   THEN ch.NewPrimary   ELSE cc.IsPrimary END,
            cc.DoNotMail    = CASE WHEN @DoFlags  = 1 AND ch.NewDoNotMail <> ch.OldDoNotMail THEN ch.NewDoNotMail ELSE cc.DoNotMail END,
            cc.UpdatedDate  = SYSUTCDATETIME(),
            cc.UpdateUserID = 0
        FROM dbo.CustomerContacts AS cc
        INNER JOIN #Chg AS ch
                ON ch.CustomerContactId = cc.CustomerContactId
               AND ch.CustomerId = cc.CustomerId
        WHERE (@DoActive = 1 AND ch.NewActive    <> ch.OldActive    AND cc.IsActive  <> ch.NewActive)
           OR (@DoFlags  = 1 AND ch.NewPrimary   <> ch.OldPrimary   AND cc.IsPrimary <> ch.NewPrimary)
           OR (@DoFlags  = 1 AND ch.NewDoNotMail <> ch.OldDoNotMail AND cc.DoNotMail <> ch.NewDoNotMail);

        SET @Updated = @@ROWCOUNT;

        IF @DoActive = 1
        BEGIN
            INSERT INTO #PortalRevokeCandidates (Email)
            SELECT DISTINCT ch.Email FROM #Chg AS ch
            WHERE ch.NewActive = 0 AND ch.OldActive = 1 AND ch.Email IS NOT NULL;

            EXEC dbo.RevokeCustomerPortalAccess @Reason = N'Sync', @Revoked = @Revoked OUTPUT;
        END

    COMMIT TRANSACTION;

    SELECT @Updated AS RowsUpdated, @Revoked AS EmailsRevoked;

    /* One kind was written, the other refused: say so, so the job fails visibly. */
    IF @DoActive = 0 OR @DoFlags = 0
    BEGIN
        SET @Msg = CONCAT(
            N'stg.SyncCustomerContactsActiveFromPriority: ',
            CASE WHEN @DoActive = 0
                 THEN CONCAT(@ActiveChanges, N' IsActive changes refused (over @MaxChanges = ', @MaxChanges, N'); the flag changes were written.')
                 ELSE CONCAT(@FlagChanges, N' flag changes refused (over @MaxFlagChanges = ', @MaxFlagChanges, N'); the IsActive changes were written.') END,
            N' Read the dry run; if the change is right, run once by hand with that limit = NULL.');
        IF @DoActive = 0 THROW 51086, @Msg, 1;
        THROW 51087, @Msg, 1;
    END
END
GO
