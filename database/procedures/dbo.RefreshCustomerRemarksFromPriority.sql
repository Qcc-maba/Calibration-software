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
    1,125 MABA rows on STAGE. The first version joined CustomerId = CUST, and its 2026-08-25 run on
    STAGE wrote another customer's remark into 269 rows: the Priority text of whichever customer's
    CUST happened to equal our CustomerId. On PROD it was deployed but never applied (no large
    UpdatedDate cluster). SEPHARM rows (source 2) come from a different Priority company. They are
    left alone, because amaba.dbo.CUSTOMERSTEXT is not their source.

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

    CREATE TABLE #Src (CUST INT PRIMARY KEY, Rebuilt NVARCHAR(MAX) COLLATE DATABASE_DEFAULT);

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

    SELECT r.CustomerId, r.CustomerIdFromSource, s.Rebuilt,
           CAST(DECOMPRESS(r.CustomerRemark) AS NVARCHAR(MAX)) AS Current_
    INTO #Rows
    FROM dbo.CustomerRemarks AS r
    LEFT JOIN #Src AS s ON s.CUST = r.CustomerIdFromSource
    WHERE r.IsDeleted = 0
      AND r.SourceId = @MabaSource;

    SELECT CustomerId, CustomerIdFromSource, Rebuilt, Current_
    INTO #Diff
    FROM #Rows
    WHERE Rebuilt IS NOT NULL
      AND ISNULL(Current_, N'') <> Rebuilt;

    /* What the first version did wrong, still sitting in the table: the text matches the Priority
       remark of the customer whose CUST equals our CustomerId, not this customer's own. Reported so
       a run on any database shows whether it was hit. */
    DECLARE @CrossWritten INT = (
        SELECT COUNT(*)
        FROM #Rows AS r
        INNER JOIN #Src AS other ON other.CUST = r.CustomerId
        WHERE r.CustomerId <> r.CustomerIdFromSource
          AND r.Current_ = other.Rebuilt
          AND ISNULL(r.Rebuilt, N'') <> other.Rebuilt);

    SELECT (SELECT COUNT(*) FROM #Rows)                       AS ActiveMabaRows,
           (SELECT COUNT(*) FROM #Src)                        AS FoundInPriority,
           (SELECT COUNT(*) FROM #Rows WHERE Rebuilt IS NULL) AS MissingInPriority,
           @CrossWritten                                      AS CrossWrittenFromOtherCustomer,
           (SELECT COUNT(*) FROM #Diff)                       AS WouldRewrite;

    IF @Apply = 1
    BEGIN
        UPDATE r
        SET CustomerRemark = COMPRESS(d.Rebuilt),
            UpdatedDate    = GETDATE()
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

        SELECT CustomerId, CustomerIdFromSource, LEFT(Current_, 90) AS remark_
        FROM #Rows WHERE Rebuilt IS NULL ORDER BY CustomerId;
    END
END
