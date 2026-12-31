/*
    dbo.RefreshOrderAttachmentsCache                                          MBA-930, MBA-1150
    ---------------------------------------------------------------------------------------------
    Fills dbo.CrmOrderAttachments from Priority's EXTFILES over the linked server
    (dbo.PriorityLinkedServer). Mirrors dbo.RefreshCrmTextCache: full rebuild by default, incremental
    top-up for the rows a sync has just introduced.

        @IncrementalOnly = 0 : full rebuild (default).
        @IncrementalOnly = 1 : only orders that have no cached row yet.

    ONE linked-server round-trip either way. The whole TYPE='O' set is ~15,300 rows, small enough
    to pull in a single OPENQUERY and filter locally — no batching needed, unlike the ORDERSTEXT
    pull in RefreshCrmTextCache which reaches into a 1.7M-row table.

    Only orders we actually hold are kept, so the cache never grows past OrderWorkPlans.

    The shaping and the write are dbo.ApplyOrderAttachmentsCache, which reads #Ext (MBA-1150).
    Deploy it first. Returns what it returns: CachedOrders, CachedFiles, TruncatedPaths.

    PREREQUISITE ON PROD
    --------------------
    dbo.fnUnreverseVisualText exists on STAGE but NOT on PROD — it is queued in
    database/deploy-prod/03-tranche-C-new.sql. Deploy that first or this procedure will fail on
    PROD with "cannot find the user-defined function".

    Where to call it from
    ---------------------
    stg.MergeOrdersData already ends with `EXEC dbo.RefreshCrmTextCache @IncrementalOnly = 1`
    for exactly this reason: the order sync is what creates new keys, so a cache hooked there
    cannot drift and needs no SQL Agent job (the app login is db_owner on Calibrator but has no
    server-level rights and cannot create one). Adding this call beside it is the intended home —
    but stg.MergeOrdersData is a shared path, so that edit needs explicit approval and is NOT
    done here. See MBA-933.
*/
CREATE OR ALTER PROCEDURE dbo.RefreshOrderAttachmentsCache
    @IncrementalOnly BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* ------------------------------------------------------------------------------------
       Pull the whole order-attachment set in one round-trip.

       TYPE = 'O' is the order entity; IV is then ORDERS.ORD, which is what we carry as
       OrderWorkPlans.OrderSourceId. Counts by TYPE on PROD 30/08/2026: D 1,637,222 |
       I 240,375 | O 15,326 | C 3,101 — so filtering on the remote side matters.

       Keyed on (IV, EXTFILENUM). LINE is NOT a file index: it has 3 distinct values in the whole
       table and repeats inside an order, so keying on it loses files and fails the PK. See the
       header of dbo.CrmOrderAttachments.table.sql.
       ------------------------------------------------------------------------------------ */
    CREATE TABLE #Ext
    (
        ORD          INT           NOT NULL,
        EXTFILENUM   INT           NOT NULL,
        LINE         INT           NULL,
        FilePath       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        DescriptionRaw NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL
    );
    /* COLLATE DATABASE_DEFAULT is not decoration. The values arrive from OPENQUERY carrying
       Latin1_General_100_CI_AI_SC while dbo.CrmOrderAttachments is Hebrew_CI_AS, and the
       change-detection comparisons in dbo.ApplyOrderAttachmentsCache's MERGE fail with a
       collation conflict without it. Pinning the temp tables to the database default settles it
       in one place. */

    /* FILESIZE is not selected: it holds the length of EXTFILENAME, not the file size.
       See the header of dbo.CrmOrderAttachments.table.sql. */
    DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
    EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'SELECT IV, LINE, EXTFILENUM, EXTFILENAME, EXTFILEDES
           FROM amaba.dbo.EXTFILES
          WHERE TYPE = ''O''';
    SET @Sql = N'SELECT q.IV, q.EXTFILENUM, q.LINE, q.EXTFILENAME, q.EXTFILEDES FROM ' + @Oq + N' AS q';
    INSERT INTO #Ext (ORD, EXTFILENUM, LINE, FilePath, DescriptionRaw)
    EXEC sys.sp_executesql @Sql;

    /* The shaping and the write: dbo.ApplyOrderAttachmentsCache reads #Ext (MBA-1150, split out
       so it can be tested without a Priority link). It returns the summary row. */
    EXEC dbo.ApplyOrderAttachmentsCache @IncrementalOnly = @IncrementalOnly;
END
GO

/*
    Verify after the first run
    --------------------------
        EXEC dbo.RefreshOrderAttachmentsCache;          -- full rebuild

    Expected on PROD as of 30/08/2026, before filtering to the orders we hold:
        13,237 orders · 15,326 files · 35 truncated paths. Priority is live, so the first two
        drift upward; 35 has been stable.
    After filtering to OrderWorkPlans the counts will be lower — that is correct, the cache
    only covers orders the system actually knows about.

        SELECT TOP 20 ORD, EXTFILENUM, FileExtension, IsPathTruncated, Description
        FROM dbo.CrmOrderAttachments ORDER BY ORD DESC, EXTFILENUM;

        SELECT FileExtension, COUNT(*) AS Files
        FROM dbo.CrmOrderAttachments GROUP BY FileExtension ORDER BY Files DESC;

    The extension breakdown should be overwhelmingly .msg. If .pdf leads instead, the TYPE
    filter has slipped and the cache is holding the wrong entity.
*/
