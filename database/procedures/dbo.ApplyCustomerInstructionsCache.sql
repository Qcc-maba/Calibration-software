/*
    dbo.ApplyCustomerInstructionsCache                                                  MBA-804
    ---------------------------------------------------------------------------------------------
    The local half of dbo.RefreshCustomerInstructionsCache: rebuilds dbo.CrmCustomerInstructions
    from the rows that procedure pulled from Priority. Split out so it can be tested on a database
    with no Priority link: database/tests/Test-CustomerAttachments.sql (section 5) fills the two
    temp tables by hand and calls this.

    Expects, created by the caller:
        #InstrFp    (CUST INT, LineCount INT, ByteCount BIGINT, [Checksum] INT)
                    the fingerprint of EVERY customer that has text in Priority
        #InstrLines (CUST INT, TEXTLINE INT, TEXTORD INT, [TEXT] NVARCHAR(200))
                    the lines of the customers to rebuild; may be empty

    What it does
      * Each customer in #InstrLines is rebuilt: its lines reversed one by one (Priority stores
        them in visual order: the first line of West Pharma's reads 'il,vid,p >elyts<') and joined
        in TEXTLINE, TEXTORD order with a space, as dbo.RefreshCrmTextCache does for the other
        Priority texts. A space, not nothing: Priority wraps at a word boundary and drops the space.
        A plain REVERSE, never dbo.fnUnreverseVisualText, which peels trailing punctuation and
        would turn '<style>' into 'style>'.
      * Its text is dbo.fnStripHtml of that HTML, the same renderer as the order instructions
        column beside it on the coordinator table.
      * A cached customer that is no longer in #InstrFp (its tab was emptied in Priority, or we no
        longer hold it) is removed. An empty #InstrFp is refused: that is a failed pull, not
        "nobody has instructions", and would wipe the cache.

    Only MABA customers this database holds are kept (amaba's CUST = CustomerIdFromSource only for
    MABA rows, MBA-941).

    Returns one row: CachedCustomers, Rebuilt, Removed.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.ApplyCustomerInstructionsCache
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF OBJECT_ID('tempdb..#InstrFp') IS NULL OR OBJECT_ID('tempdb..#InstrLines') IS NULL
        THROW 51287, N'ApplyCustomerInstructionsCache: the caller must create #InstrFp and #InstrLines.', 1;

    IF NOT EXISTS (SELECT 1 FROM #InstrFp)
        THROW 51288, N'ApplyCustomerInstructionsCache: #InstrFp is empty; refusing to treat that as "no customer has instructions" and empty the cache.', 1;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');
    IF @MabaSource IS NULL
        THROW 51289, N'ApplyCustomerInstructionsCache: dbo.Source has no MABA row; refusing to guess which customers amaba''s CUST means.', 1;

    CREATE TABLE #Held (CUST INT NOT NULL PRIMARY KEY);
    INSERT INTO #Held (CUST)
    SELECT DISTINCT TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT)
    FROM dbo.Customers AS c
    WHERE c.SourceId = @MabaSource
      AND ISNULL(c.IsDeleted, 0) = 0
      AND TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT) IS NOT NULL;

    /* Built outside the transaction: the strip takes up to a second or so per large document, and
       the first run rebuilds every customer. */
    CREATE TABLE #Built
    (
        CUST       INT            NOT NULL PRIMARY KEY,
        LineCount  INT            NOT NULL,
        ByteCount  BIGINT         NOT NULL,
        [Checksum] INT            NOT NULL,
        Html       NVARCHAR(MAX)  COLLATE DATABASE_DEFAULT NULL,
        [Text]     NVARCHAR(MAX)  COLLATE DATABASE_DEFAULT NULL
    );

    INSERT INTO #Built (CUST, LineCount, ByteCount, [Checksum], Html)
    SELECT f.CUST, f.LineCount, f.ByteCount, f.[Checksum], h.Html
    FROM #InstrFp AS f
    JOIN #Held    AS held ON held.CUST = f.CUST
    JOIN (
            SELECT l.CUST,
                   Html = STRING_AGG(REVERSE(CONVERT(NVARCHAR(MAX), ISNULL(l.[TEXT], N''))), N' ')
                              WITHIN GROUP (ORDER BY l.TEXTLINE, l.TEXTORD)
            FROM #InstrLines AS l
            GROUP BY l.CUST
         ) AS h ON h.CUST = f.CUST;

    UPDATE #Built SET [Text] = NULLIF(LTRIM(RTRIM(dbo.fnStripHtml(Html))), N'');

    DECLARE @Rebuilt INT = (SELECT COUNT(*) FROM #Built), @Removed INT;

    BEGIN TRY
        BEGIN TRAN;

        MERGE dbo.CrmCustomerInstructions AS dest
        USING #Built AS src ON dest.CUST = src.CUST
        WHEN MATCHED THEN UPDATE SET
             dest.LineCount        = src.LineCount,
             dest.ByteCount        = src.ByteCount,
             dest.[Checksum]       = src.[Checksum],
             dest.InstructionsZ    = COMPRESS(src.Html),
             dest.InstructionsText = src.[Text],
             dest.FetchedAt        = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET THEN
             INSERT (CUST, LineCount, ByteCount, [Checksum], InstructionsZ, InstructionsText, FetchedAt)
             VALUES (src.CUST, src.LineCount, src.ByteCount, src.[Checksum], COMPRESS(src.Html),
                     src.[Text], SYSUTCDATETIME());

        DELETE ci
        FROM dbo.CrmCustomerInstructions AS ci
        WHERE NOT EXISTS (SELECT 1 FROM #InstrFp AS f JOIN #Held AS h ON h.CUST = f.CUST
                          WHERE f.CUST = ci.CUST);
        SET @Removed = @@ROWCOUNT;

        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH

    SELECT CachedCustomers = (SELECT COUNT(*) FROM dbo.CrmCustomerInstructions),
           Rebuilt         = @Rebuilt,
           Removed         = @Removed;
END
GO
