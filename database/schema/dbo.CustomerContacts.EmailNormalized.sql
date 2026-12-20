/*
    CustomerContacts - EmailNormalized                                                 MBA-1085
    ---------------------------------------------------------------------------------------------
    Every portal lookup matches a visitor to their contact rows with
    LOWER(LTRIM(RTRIM(CustomerContactEmail))) = @Email. An expression on the column cannot use an
    index, and the table has none on the e-mail anyway, so each lookup scans all ~60,000 rows.

    MBA-1085 adds a check on EVERY portal request (dbo.CheckCustomerPortalSession: does this
    e-mail still have an active contact?). This column is the same expression, persisted and
    indexed, so that check is an index seek.

    LOWER, LTRIM and RTRIM are deterministic, so the column can be PERSISTED and indexed. Nothing
    writes it: SQL Server keeps it in step with CustomerContactEmail. INSERT statements that name
    their columns, which all of ours do, are unaffected.

    AN INDEXED COMPUTED COLUMN HAS A PRICE: every INSERT/UPDATE/DELETE on the table must run with
    QUOTED_IDENTIFIER and ANSI_NULLS ON (plus the ANSI options every driver turns on), or it fails
    with error 1934. A procedure keeps the QUOTED_IDENTIFIER it was created with. Checked on STAGE
    and PROD 2026-12-20: the only modules naming CustomerContacts with QUOTED_IDENTIFIER OFF are
    dbo.VerifyCustomerPortalOtp (rewritten with it ON in MBA-1085), dbo.LogCalibrationReportSend
    and dbo.usp_SyncHealthCheck, and those two only read the table. Recheck before deploying:

        SELECT s.name + '.' + o.name, m.uses_quoted_identifier, m.uses_ansi_nulls
        FROM sys.sql_modules m JOIN sys.objects o ON o.object_id = m.object_id
        JOIN sys.schemas s ON s.schema_id = o.schema_id
        WHERE m.definition LIKE '%CustomerContacts%'
          AND (m.uses_quoted_identifier = 0 OR m.uses_ansi_nulls = 0);

    Safe to re-run.
*/
IF COL_LENGTH('dbo.CustomerContacts', 'EmailNormalized') IS NULL
    ALTER TABLE dbo.CustomerContacts
        ADD EmailNormalized AS LOWER(LTRIM(RTRIM(CustomerContactEmail))) PERSISTED;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID('dbo.CustomerContacts')
                 AND name = 'IX_CustomerContacts_EmailNormalized')
    CREATE NONCLUSTERED INDEX IX_CustomerContacts_EmailNormalized
        ON dbo.CustomerContacts (EmailNormalized)
        INCLUDE (IsActive, IsDeleted, CustomerId);
GO
