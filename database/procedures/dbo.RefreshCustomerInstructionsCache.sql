/*
    dbo.RefreshCustomerInstructionsCache                                                MBA-804
    ---------------------------------------------------------------------------------------------
    Brings dbo.CrmCustomerInstructions up to date with the customers' "הוראות טכניות" tab in
    Priority (amaba.dbo.MBA_CUSTOMERSTEXT), over this database's Priority link
    (dbo.PriorityLinkedServer, MBA-1028). ReportArchiveSync calls it every cycle.

    Pulling the whole table each time would move ~46 MB (782k lines) for a text that rarely
    changes, and Priority keeps no change date for it. So:
      1. One query, computed ON THE PRIORITY SIDE, returns a fingerprint per customer: line count,
         byte count and CHECKSUM_AGG(BINARY_CHECKSUM(TEXTLINE, TEXTORD, TEXT)). 4,172 rows,
         ~5 s against priority-test (30/12/2026).
      2. Only customers we hold whose fingerprint differs from the cache (or that are not cached)
         have their lines pulled, in batches of @Batch customers per round-trip. The first run
         pulls everyone; after that, a typical cycle pulls nothing or a few customers.
      3. dbo.ApplyCustomerInstructionsCache rebuilds them and drops customers whose tab is gone.

    A checksum can miss a change (two edits that cancel out in the XOR). Line and byte counts make
    that unlikely, and @Full = 1 rebuilds everyone regardless.

    The pull of a batch is "WHERE CUST IN (<list>)" inside OPENQUERY. OPENQUERY's query text is
    limited to 8 KB; 400 customer numbers are about 3 KB.

    Params
      @Full  BIT = 0   1 = rebuild every customer, not only the changed ones
      @Batch INT = 400 customers per remote round-trip
    Returns what dbo.ApplyCustomerInstructionsCache returns: CachedCustomers, Rebuilt, Removed.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.RefreshCustomerInstructionsCache
    @Full  BIT = 0,
    @Batch INT = 400
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @Batch IS NULL OR @Batch < 1 OR @Batch > 1000
        THROW 51290, N'RefreshCustomerInstructionsCache: @Batch must be 1..1000 (the OPENQUERY text is limited to 8 KB).', 1;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');
    IF @MabaSource IS NULL
        THROW 51289, N'RefreshCustomerInstructionsCache: dbo.Source has no MABA row; refusing to guess which customers amaba''s CUST means.', 1;

    CREATE TABLE #InstrFp
    (
        CUST       INT    NOT NULL PRIMARY KEY,
        LineCount  INT    NOT NULL,
        ByteCount  BIGINT NOT NULL,
        [Checksum] INT    NOT NULL
    );

    /* NVARCHAR + COLLATE DATABASE_DEFAULT: Priority's varchar would arrive as '?' for Hebrew in
       this database's collation. */
    CREATE TABLE #InstrLines
    (
        CUST     INT           NOT NULL,
        TEXTLINE INT           NULL,
        TEXTORD  INT           NULL,
        [TEXT]   NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL
    );

    /* 1. Fingerprints, computed by Priority. */
    DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
    EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'SELECT CUST,
                  COUNT(*) AS LineCount,
                  SUM(CAST(DATALENGTH(TEXT) AS BIGINT)) AS ByteCount,
                  CHECKSUM_AGG(BINARY_CHECKSUM(TEXTLINE, TEXTORD, TEXT)) AS Chk
             FROM amaba.dbo.MBA_CUSTOMERSTEXT
            GROUP BY CUST';
    /* ISNULL on both: a customer whose lines are all NULL would otherwise fail the NOT NULLs and
       the refresh for everyone. */
    SET @Sql = N'SELECT q.CUST, q.LineCount, ISNULL(q.ByteCount, 0), ISNULL(q.Chk, 0) FROM ' + @Oq + N' AS q';

    INSERT INTO #InstrFp (CUST, LineCount, ByteCount, [Checksum])
    EXEC sys.sp_executesql @Sql;

    /* 2. Who needs their lines. */
    CREATE TABLE #Changed (CUST INT NOT NULL PRIMARY KEY);

    INSERT INTO #Changed (CUST)
    SELECT f.CUST
    FROM #InstrFp AS f
    WHERE EXISTS (SELECT 1 FROM dbo.Customers AS c
                  WHERE c.SourceId = @MabaSource
                    AND ISNULL(c.IsDeleted, 0) = 0
                    AND TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT) = f.CUST)
      AND (   @Full = 1
           OR NOT EXISTS (SELECT 1 FROM dbo.CrmCustomerInstructions AS ci
                          WHERE ci.CUST = f.CUST
                            AND ci.LineCount  = f.LineCount
                            AND ci.ByteCount  = f.ByteCount
                            AND ci.[Checksum] = f.[Checksum]));

    /* 3. Their lines, @Batch customers per round-trip. */
    DECLARE @Ids NVARCHAR(MAX), @Remote NVARCHAR(MAX);
    DECLARE @Queue TABLE (CUST INT NOT NULL PRIMARY KEY);
    INSERT INTO @Queue (CUST) SELECT CUST FROM #Changed;

    WHILE EXISTS (SELECT 1 FROM @Queue)
    BEGIN
        SELECT @Ids = STRING_AGG(CAST(b.CUST AS NVARCHAR(12)), N',')
        FROM (SELECT TOP (@Batch) CUST FROM @Queue ORDER BY CUST) AS b;

        /* Integers only, from our own table: nothing here can carry a quote. */
        SET @Remote = N'SELECT CUST, TEXTLINE, TEXTORD, TEXT
                 FROM amaba.dbo.MBA_CUSTOMERSTEXT
                WHERE CUST IN (' + @Ids + N')';
        EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = @Remote;
        SET @Sql = N'SELECT q.CUST, q.TEXTLINE, q.TEXTORD, q.TEXT FROM ' + @Oq + N' AS q';

        INSERT INTO #InstrLines (CUST, TEXTLINE, TEXTORD, [TEXT])
        EXEC sys.sp_executesql @Sql;

        DELETE FROM @Queue WHERE CUST IN (SELECT TOP (@Batch) CUST FROM @Queue ORDER BY CUST);
    END

    /* 4. Rebuild and prune. */
    EXEC dbo.ApplyCustomerInstructionsCache;
END
GO
