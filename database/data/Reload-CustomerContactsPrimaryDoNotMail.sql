/*
    Reloading CustomerContacts.IsPrimary and DoNotMail from Priority                  (MBA-1115)
    ---------------------------------------------------------------------------------------------
    stg.MergeCustomersContactsData read an empty staged flag as 0, and the hourly SSIS load leaves
    both flags empty, so every hour it reset them on the ~2,500 contacts it carries. MBA-1115 makes
    the merge keep the row's value instead. That stops new damage; this script repairs what is
    already stored, once per database, after the merge fix is deployed there.

    Measured 2026-12-21 (rows matched to a PHONEBOOK row; Priority = PHONEBOOK, CUST > 0):
                                              PROD     STAGE
        Priority ORDFLAG = 'Y'               2,524     2,523
        Priority MBA_NOTMAIL = 'Y'             585       585
        our IsPrimary = 1                      220       202
        ORDFLAG = 'Y' but IsPrimary = 0      2,511     2,510   -> set to 1
        MBA_NOTMAIL = 'Y' but DoNotMail = 0     49        49   -> set to 1 (all live and active
                                                                  on PROD: they could be e-mailed)
        IsPrimary = 1 but no ORDFLAG             3         3   -> set to 0 (Priority moved it)
        DoNotMail = 1 but no MBA_NOTMAIL         0         0

    WHY NOT stg.LoadCustomerContactsFromPriority + the merge, as the ticket first suggested:
    that empties and refills stg.stg_CustomerContacts, which the SSIS load also writes, and then
    re-merges names, phones and e-mails on ~60,000 rows (with portal revocation for any address
    that moved) to correct two flags. This touches the two flags and nothing else.

    WHAT IT CHANGES
      - dbo.CustomerContacts.IsPrimary := ORDFLAG = 'Y', DoNotMail := MBA_NOTMAIL = 'Y', only where
        either differs, plus UpdatedDate / UpdateUserID = 0 as the sync procedures do.
      - Matched exactly as the MBA-922 loader + merge match: PHONE = CustomerContactIdFromSource,
        SourceId = the source of the customer whose CustomerIdFromSource = CUST. Addressed by
        Priority key, never by an id list - ids differ between STAGE and PROD.
      - NOT rows with no Priority id (added by hand), NOT rows whose PHONE is no longer in
        PHONEBOOK (no evidence either way), NOT deleted rows (IsDeleted = 1).
      - NOT IsActive: stg.SyncCustomerContactsActiveFromPriority owns it (MBA-1085).

    Linked server: built with dbo.BuildPriorityOpenQuery (MBA-1028), so the same file reads
    priority-test on STAGE and live Priority on PROD.

    Run with @Apply = 0 first: the summary and the plan, touching nothing. @Apply = 1 writes in one
    transaction and rolls back if the row count is not the plan's. A second run plans zero rows.

    TEST HOOK: when the session has created #PhonebookFlagsFixture (PHONE INT, CUST INT,
    ORDFLAG NVARCHAR(10), NOTMAIL NVARCHAR(10)), its rows are read INSTEAD of Priority, so the
    script can be tested on a database with no Priority link. Nothing in production creates it.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

/* 1. Priority's flags for every PHONEBOOK row (~54,000 rows; the read takes well under a second). */
DROP TABLE IF EXISTS #Raw;
CREATE TABLE #Raw
(
    PHONE   INT NULL,
    CUST    INT NULL,
    ORDFLAG NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL,
    NOTMAIL NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL
);

IF OBJECT_ID('tempdb..#PhonebookFlagsFixture') IS NOT NULL
BEGIN
    INSERT INTO #Raw (PHONE, CUST, ORDFLAG, NOTMAIL)
    SELECT f.PHONE, f.CUST, f.ORDFLAG, f.NOTMAIL FROM #PhonebookFlagsFixture AS f;
END
ELSE
BEGIN
    DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
    EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'
        SELECT PHONE, CUST,
               ORDFLAG = LTRIM(RTRIM(ISNULL(ORDFLAG, ''''))),
               NOTMAIL = LTRIM(RTRIM(ISNULL(MBA_NOTMAIL, '''')))
        FROM amaba.dbo.PHONEBOOK
        WHERE CUST > 0';
    SET @Sql = N'SELECT PHONE, CUST, ORDFLAG, NOTMAIL FROM ' + @Oq;
    INSERT INTO #Raw (PHONE, CUST, ORDFLAG, NOTMAIL)
    EXEC sys.sp_executesql @Sql;
END

/* PHONE is PHONEBOOK's key (53,850 rows, 53,850 distinct on 2026-12-20). */
DROP TABLE IF EXISTS #PB;
SELECT DISTINCT
       r.PHONE,
       r.CUST,
       CAST(CASE WHEN r.ORDFLAG = N'Y' THEN 1 ELSE 0 END AS BIT) AS IsPrimary,
       CAST(CASE WHEN r.NOTMAIL = N'Y' THEN 1 ELSE 0 END AS BIT) AS DoNotMail
INTO #PB
FROM #Raw AS r
WHERE r.PHONE IS NOT NULL;

/* 2. The plan: every live contact row whose flags differ from Priority's. */
DROP TABLE IF EXISTS #Plan;
SELECT DISTINCT
       cc.CustomerContactId,
       cc.CustomerId,
       cc.CustomerContactIdFromSource AS PHONE,
       p.CUST,
       cc.IsActive,
       cc.IsPrimary                   AS OldIsPrimary,
       p.IsPrimary                    AS NewIsPrimary,
       cc.DoNotMail                   AS OldDoNotMail,
       p.DoNotMail                    AS NewDoNotMail
INTO #Plan
FROM #PB AS p
INNER JOIN dbo.Customers AS c
        ON c.CustomerIdFromSource = p.CUST
INNER JOIN dbo.CustomerContacts AS cc
        ON cc.CustomerContactIdFromSource = p.PHONE
       AND cc.SourceId = c.SourceId
       AND cc.CustomerId = c.CustomerId
WHERE cc.IsDeleted = 0
  AND (cc.IsPrimary <> p.IsPrimary OR cc.DoNotMail <> p.DoNotMail);

DECLARE @PlanRows INT = (SELECT COUNT(*) FROM #Plan);

SELECT CASE WHEN @Apply = 1 THEN 'APPLY' ELSE 'DRY RUN' END                          AS Mode,
       DB_NAME()                                                                    AS Db,
       (SELECT COUNT(*) FROM #PB)                                                   AS PhonebookRows,
       (SELECT COUNT(*) FROM #PB WHERE IsPrimary = 1)                               AS PriorityOrdflag,
       (SELECT COUNT(*) FROM #PB WHERE DoNotMail = 1)                               AS PriorityNotmail,
       @PlanRows                                                                    AS RowsToChange,
       (SELECT COUNT(*) FROM #Plan WHERE NewIsPrimary = 1 AND OldIsPrimary = 0)     AS PrimaryOn,
       (SELECT COUNT(*) FROM #Plan WHERE NewIsPrimary = 0 AND OldIsPrimary = 1)     AS PrimaryOff,
       (SELECT COUNT(*) FROM #Plan WHERE NewDoNotMail = 1 AND OldDoNotMail = 0)     AS DoNotMailOn,
       (SELECT COUNT(*) FROM #Plan WHERE NewDoNotMail = 0 AND OldDoNotMail = 1)     AS DoNotMailOff;

IF @Apply = 1 AND @PlanRows > 0
BEGIN
    BEGIN TRAN;

    UPDATE cc
    SET    cc.IsPrimary    = pl.NewIsPrimary,
           cc.DoNotMail    = pl.NewDoNotMail,
           cc.UpdatedDate  = GETDATE(),
           cc.UpdateUserID = 0
    FROM   dbo.CustomerContacts AS cc
    INNER JOIN #Plan AS pl
            ON pl.CustomerContactId = cc.CustomerContactId
           AND pl.CustomerId        = cc.CustomerId
    /* re-checked: the row may have moved since the read */
    WHERE  cc.IsPrimary = pl.OldIsPrimary
      AND  cc.DoNotMail = pl.OldDoNotMail;

    IF @@ROWCOUNT <> @PlanRows
    BEGIN
        ROLLBACK;
        RAISERROR('Row count differs from the plan; rolled back. Run the dry run again.', 16, 1);
        RETURN;
    END

    COMMIT;
END

/* The plan, DoNotMail first: those are the rows that matter before anything is sent. */
SELECT TOP (200) CASE WHEN @Apply = 1 THEN 'APPLIED' ELSE 'DRY RUN' END AS Mode, *
FROM #Plan
ORDER BY CASE WHEN NewDoNotMail <> OldDoNotMail THEN 0 ELSE 1 END, CUST, PHONE;
GO
