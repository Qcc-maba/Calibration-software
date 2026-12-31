/*
    dbo.ApplyOrderAttachmentsCache                                            MBA-930, MBA-1150
    ---------------------------------------------------------------------------------------------
    The local half of dbo.RefreshOrderAttachmentsCache: shapes the rows that procedure pulled from
    Priority's EXTFILES into #Ext and writes them into dbo.CrmOrderAttachments. Split out (MBA-1150)
    so the shaping can be tested on a database with no Priority link (the local copies have none):
    database/tests/Test-OrderAttachmentConversion.sql fills #Ext by hand and calls this. The same
    split as dbo.ApplyCustomerAttachmentsCache (MBA-804).

        @IncrementalOnly = 0 : full rebuild (default). #Ext must hold every TYPE 'O' file.
        @IncrementalOnly = 1 : only orders that have no cached row yet.

    Expects, created by the caller:
        #Ext (ORD INT, EXTFILENUM INT, LINE INT, FilePath NVARCHAR(200), DescriptionRaw NVARCHAR(200))

    Only orders we actually hold are kept, so the cache never grows past OrderWorkPlans.

    PREREQUISITE ON PROD: dbo.fnUnreverseVisualText (see dbo.RefreshOrderAttachmentsCache).

    Returns one row: CachedOrders, CachedFiles, TruncatedPaths.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.ApplyOrderAttachmentsCache
    @IncrementalOnly BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF OBJECT_ID('tempdb..#Ext') IS NULL
        THROW 51290, N'ApplyOrderAttachmentsCache: the caller must create and fill #Ext.', 1;

    /* Keep only orders we hold, and in incremental mode only those not cached yet. */
    CREATE TABLE #Wanted (ORD INT NOT NULL PRIMARY KEY);

    INSERT INTO #Wanted (ORD)
    SELECT DISTINCT wp.OrderSourceId
    FROM dbo.OrderWorkPlans AS wp
    WHERE wp.OrderSourceId IS NOT NULL
      AND ISNULL(wp.IsCancelled, 0) = 0
      AND EXISTS (SELECT 1 FROM #Ext e WHERE e.ORD = wp.OrderSourceId)
      AND (@IncrementalOnly = 0
           OR NOT EXISTS (SELECT 1 FROM dbo.CrmOrderAttachments c WHERE c.ORD = wp.OrderSourceId));

    /* ------------------------------------------------------------------------------------
       Shape the rows.

       IsPathTruncated: the source column is varchar(80) and Priority cuts anything longer.
       35 rows sit exactly at 80 characters; their names end mid-extension (.ms, .m, .pd) and
       the file cannot be located. The normal length is 74, so >= 80 is a clean signal rather
       than a guess. That count has stayed at 35 while the total grew.

       FileExtension is taken only when the path is NOT truncated - a cut name's tail is not an
       extension, and treating it as one would send the converter after a file type that does
       not exist. Nor is it taken when the last dot is in a folder name, or when the tail after
       it is longer than 20 characters: "Agreement v1.signed by customer final" has a dot but no
       extension, and its tail would not fit NVARCHAR(20) and fail the refresh for every order,
       every cycle (MBA-1150, the fix MBA-804 made on the customer side). NULL lets the converter
       report that one file as of unknown type.
       ------------------------------------------------------------------------------------ */
    CREATE TABLE #Shaped
    (
        ORD             INT           NOT NULL,
        EXTFILENUM      INT           NOT NULL,
        LINE            INT           NULL,
        FilePath        NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        FileExtension   NVARCHAR(20)  COLLATE DATABASE_DEFAULT NULL,
        Description     NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        DescriptionRaw  NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        IsPathTruncated BIT           NOT NULL,
        PRIMARY KEY (ORD, EXTFILENUM)
    );

    INSERT INTO #Shaped (ORD, EXTFILENUM, LINE, FilePath, FileExtension,
                         Description, DescriptionRaw, IsPathTruncated)
    SELECT
        e.ORD,
        e.EXTFILENUM,
        e.LINE,
        RTRIM(e.FilePath),
        CASE
            WHEN LEN(RTRIM(e.FilePath)) >= 80 THEN NULL          /* truncated: tail is not an extension */
            WHEN r.Dot IN (0, 1)              THEN NULL          /* no dot, or a trailing one (file.) */
            WHEN r.Sep > 0 AND r.Sep < r.Dot  THEN NULL          /* the dot is in a folder name */
            WHEN r.Dot - 1 > 20               THEN NULL          /* a dot, but no extension */
            ELSE LOWER(RIGHT(RTRIM(e.FilePath), r.Dot - 1))
        END,
        dbo.fnUnreverseVisualText(RTRIM(e.DescriptionRaw)),
        RTRIM(e.DescriptionRaw),
        CASE WHEN LEN(RTRIM(e.FilePath)) >= 80 THEN 1 ELSE 0 END
    FROM #Ext AS e
    JOIN #Wanted AS w ON w.ORD = e.ORD
    /* Positions counted from the end. Old rows use / (P:/Tomax/...), so both separators count. */
    CROSS APPLY (SELECT Dot = CHARINDEX('.', REVERSE(RTRIM(e.FilePath))),
                        Sep = CHARINDEX('\', REVERSE(REPLACE(RTRIM(e.FilePath), '/', '\')))) AS r;

    BEGIN TRY
        BEGIN TRAN;

        IF @IncrementalOnly = 0
            TRUNCATE TABLE dbo.CrmOrderAttachments;

        /* MERGE rather than plain INSERT so a re-run after a partial failure is a no-op
           instead of a primary-key violation, and so an incremental run can still correct a
           description Priority has since edited. */
        MERGE dbo.CrmOrderAttachments AS dest
        USING #Shaped AS src
           ON dest.ORD = src.ORD AND dest.EXTFILENUM = src.EXTFILENUM
        WHEN MATCHED AND (
                   ISNULL(dest.FilePath, N'')       <> ISNULL(src.FilePath, N'')
                OR ISNULL(dest.FileExtension, N'')  <> ISNULL(src.FileExtension, N'')
                OR ISNULL(dest.Description, N'')    <> ISNULL(src.Description, N'')
                OR ISNULL(dest.DescriptionRaw, N'') <> ISNULL(src.DescriptionRaw, N'')
                OR dest.IsPathTruncated             <> src.IsPathTruncated
                OR ISNULL(dest.LINE, -1)            <> ISNULL(src.LINE, -1)
             )
        THEN UPDATE SET
                 dest.LINE            = src.LINE,
                 dest.FilePath        = src.FilePath,
                 dest.FileExtension   = src.FileExtension,
                 dest.Description     = src.Description,
                 dest.DescriptionRaw  = src.DescriptionRaw,
                 dest.IsPathTruncated = src.IsPathTruncated,
                 dest.FetchedAt       = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET
        THEN INSERT (ORD, EXTFILENUM, LINE, FilePath, FileExtension,
                     Description, DescriptionRaw, IsPathTruncated, FetchedAt)
             VALUES (src.ORD, src.EXTFILENUM, src.LINE, src.FilePath, src.FileExtension,
                     src.Description, src.DescriptionRaw, src.IsPathTruncated,
                     SYSUTCDATETIME())
        /* Only on a full rebuild: an order whose files Priority has removed must lose them
           here too. In incremental mode #Shaped holds just the new orders, so deleting on
           "not in source" would wipe the entire existing cache. */
        WHEN NOT MATCHED BY SOURCE AND @IncrementalOnly = 0
        THEN DELETE;

        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH

    /* What moved, so a caller can log it. */
    SELECT
        CachedOrders    = COUNT(DISTINCT ORD),
        CachedFiles     = COUNT(*),
        TruncatedPaths  = ISNULL(SUM(CAST(IsPathTruncated AS INT)), 0)
    FROM dbo.CrmOrderAttachments;
END
GO
