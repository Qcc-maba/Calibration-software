-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.RefreshCustomerRemarksFromPriority                                     MBA-902, MBA-941
    ---------------------------------------------------------------------------------------------
    Rebuilds dbo.CustomerRemarks.CustomerRemark from Priority, with the word breaks intact.

    953 of the 1,012 active rows have their words glued together - "סעיףתקציבי", "מחיריםמיוחדים",
    "מיוחדותלשינוע", "המתנההמלאה". Priority stores this text one row per wrapped line in
    amaba.dbo.CUSTOMERSTEXT (CUST, TEXT, TEXTLINE, TEXTORD) and wraps at a word boundary WITHOUT
    keeping the space, so joining the lines with nothing welds the last word of each line to the
    first word of the next. Same defect, same cause, as the order instructions in
    dbo.RefreshCrmTextCache - this is the second pipeline carrying it.

    The text is also character-reversed in Priority, hence the REVERSE.

    THE KEY (MBA-941)
    -----------------
    A row is matched to Priority by CustomerIdFromSource (= amaba CUST) and the MABA source, never by
    CustomerId. CustomerId is this database's identity column. It equals CUST on only 381 of the
    1,125 MABA rows on STAGE. The first version joined CustomerId = CUST, with no source filter, and
    its 2026-08-25 run on STAGE wrote another customer's remark into 269 MABA rows: the Priority text
    of whichever customer's CUST happened to equal our CustomerId. On PROD it was deployed but never
    applied (no large UpdatedDate cluster). Only MABA rows are rewritten here. SEPHARM and Gefen rows
    come from other Priority companies, and amaba.dbo.CUSTOMERSTEXT is not their source.

    DAMAGE FROM THE FIRST VERSION
    -----------------------------
    The dry run looks for it on every source, because the first version did not filter by source.
    A row counts as cross-written when its text is, byte for byte, the current Priority remark of the
    customer whose CUST equals our CustomerId, and not its own.
      * MABA rows that still have Priority text are repaired by the normal rewrite.
      * MABA rows whose own text is gone from Priority, and rows of other sources, cannot be
        repaired from amaba. They are listed for handling by hand.
    The count is a LOWER BOUND: a row is recognised only while the other customer's text is still
    what it was on the day of the bad run. An undetected MABA row is repaired anyway, because it
    differs from its own text.

    WHY THE REPAIR LASTS
    --------------------
    The gluing happens BEFORE SQL Server: the SSIS package fills stg_CustomerRemarks from
    amaba.dbo.vwGetCustomersRemarks, which joins the lines with ''. But stg.MergeCustomerRemarks
    rewrites a row only when the source TextHash changes, and this procedure leaves TextHash alone.
    So a repaired row stays repaired until that customer's text is edited in Priority. Then the
    sync brings the glued form back for that customer, and a re-run fixes it again. The real cure
    is a separator in that view.

    REMARKS GONE FROM PRIORITY
    --------------------------
    The merge never removes a row, because staging carries only the customers that come through the
    order feed, not all of them. So a remark deleted in Priority stays here. Such rows are counted
    (MissingInPriority) and listed in the dry run, but never written: IsDeleted is this system's
    own soft delete, and the source's opinion must not be folded into it.

    Text is compared with a binary collation. The database default is case- and
    accent-insensitive, and it would treat a remark that differs only in case or accents as
    already correct. Trailing spaces are still ignored: SQL Server pads strings before = and <>
    under every collation, BIN2 included.

    Only rows whose text actually differs are written, so a re-run after a clean sync is a no-op.
    Run with @Apply = 0 first: it reports what would change and touches nothing.
*/
CREATE OR ALTER PROCEDURE dbo.RefreshCustomerRemarksFromPriority
    @Apply BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');
    IF @MabaSource IS NULL
        THROW 51030, 'dbo.Source has no MABA row; refusing to guess which remarks come from amaba.', 1;

    CREATE TABLE #Src (CUST INT PRIMARY KEY, Rebuilt NVARCHAR(MAX) COLLATE Latin1_General_100_BIN2);

    /* OPENQUERY so the aggregation runs on the Priority side. */
    DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
    EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'
        SELECT CUST,
               STRING_AGG(REVERSE(CAST(TEXT AS NVARCHAR(MAX))), '' '')
                   WITHIN GROUP (ORDER BY TEXTLINE, TEXTORD) AS Rebuilt
        FROM amaba.dbo.CUSTOMERSTEXT
        GROUP BY CUST';
    SET @Sql = N'SELECT CUST, Rebuilt FROM ' + @Oq;
    INSERT INTO #Src (CUST, Rebuilt)
    EXEC sys.sp_executesql @Sql;

    /* Every active row, any source, with its own amaba text (MABA only) and the amaba text of the
       customer whose CUST equals our CustomerId - what the first version wrote. */
    SELECT x.CustomerId, x.CustomerIdFromSource, x.SourceId, x.Current_, x.Rebuilt,
           CAST(CASE WHEN x.OtherRebuilt IS NOT NULL
                      AND x.Current_ = x.OtherRebuilt
                      AND (x.SourceId <> @MabaSource
                           OR (x.CustomerId <> x.CustomerIdFromSource
                               AND ISNULL(x.Rebuilt, N'') <> x.OtherRebuilt))
                     THEN 1 ELSE 0 END AS BIT) AS CrossWritten
    INTO #Rows
    FROM (
        SELECT r.CustomerId, r.CustomerIdFromSource, r.SourceId,
               CAST(DECOMPRESS(r.CustomerRemark) AS NVARCHAR(MAX))
                   COLLATE Latin1_General_100_BIN2 AS Current_,
               own.Rebuilt   AS Rebuilt,
               other.Rebuilt AS OtherRebuilt
        FROM dbo.CustomerRemarks AS r
        LEFT JOIN #Src AS own   ON own.CUST = r.CustomerIdFromSource AND r.SourceId = @MabaSource
        LEFT JOIN #Src AS other ON other.CUST = r.CustomerId
        WHERE r.IsDeleted = 0
    ) AS x;

    SELECT CustomerId, CustomerIdFromSource, Rebuilt, Current_
    INTO #Diff
    FROM #Rows
    WHERE SourceId = @MabaSource
      AND Rebuilt IS NOT NULL
      AND ISNULL(Current_, N'') <> Rebuilt;

    SELECT (SELECT COUNT(*) FROM #Rows WHERE SourceId = @MabaSource)                     AS ActiveMabaRows,
           (SELECT COUNT(*) FROM #Src)                                                   AS FoundInPriority,
           (SELECT COUNT(*) FROM #Rows WHERE SourceId = @MabaSource AND Rebuilt IS NULL) AS MissingInPriority,
           (SELECT COUNT(*) FROM #Rows WHERE CrossWritten = 1 AND SourceId = @MabaSource
                                         AND Rebuilt IS NOT NULL)                        AS CrossWrittenRepairable,
           (SELECT COUNT(*) FROM #Rows WHERE CrossWritten = 1
                                         AND (SourceId <> @MabaSource OR Rebuilt IS NULL)) AS CrossWrittenNotRepairable,
           (SELECT COUNT(*) FROM #Diff)                                                  AS WouldRewrite;

    IF @Apply = 1
    BEGIN
        UPDATE r
        SET CustomerRemark = COMPRESS(d.Rebuilt),
            UpdatedDate    = SYSUTCDATETIME()
        FROM dbo.CustomerRemarks AS r
        INNER JOIN #Diff AS d
            ON d.CustomerId = r.CustomerId
           AND d.CustomerIdFromSource = r.CustomerIdFromSource
        WHERE r.IsDeleted = 0
          AND r.SourceId = @MabaSource;

        SELECT @@ROWCOUNT AS RowsRewritten;
    END
    ELSE
    BEGIN
        SELECT TOP (20) CustomerId, CustomerIdFromSource,
               LEFT(Current_, 90) AS before_, LEFT(Rebuilt, 90) AS after_
        FROM #Diff ORDER BY CustomerId;

        /* For handling by hand: remarks Priority no longer has, and cross-written rows that cannot
           be repaired from amaba. */
        SELECT CustomerId, CustomerIdFromSource, SourceId, CrossWritten,
               CASE WHEN SourceId <> @MabaSource THEN 'OtherSource' ELSE 'MissingInPriority' END AS reason_,
               LEFT(Current_, 90) AS remark_
        FROM #Rows
        WHERE (SourceId = @MabaSource AND Rebuilt IS NULL)
           OR (SourceId <> @MabaSource AND CrossWritten = 1)
        ORDER BY reason_, CustomerId;
    END
END
