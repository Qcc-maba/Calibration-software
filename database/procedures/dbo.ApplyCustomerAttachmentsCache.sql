/*
    dbo.ApplyCustomerAttachmentsCache                                                   MBA-804
    ---------------------------------------------------------------------------------------------
    The local half of dbo.RefreshCustomerAttachmentsCache: shapes the rows that procedure pulled
    from Priority into #CustExt and makes dbo.CrmCustomerAttachments equal to them. Split out so
    the shaping can be tested on a database with no Priority link (the local copies have none):
    database/tests/Test-CustomerAttachments.sql fills #CustExt by hand and calls this.

    Expects, created by the caller:
        #CustExt (CUST INT, EXTFILENUM INT, FilePath NVARCHAR(200), DescriptionRaw NVARCHAR(200),
                  CURDATE INT)
    It must hold EVERY customer-form file (CUSTNOTE = 0) Priority has: a customer missing from it
    loses its files here. A refresh with no rows at all is refused rather than taken to mean
    "Priority has no customer files", which on PROD would wipe 1,982 rows on a bad pull.

    Only customers this database holds, from the MABA source, are kept: CUSTEXTFILE is amaba's,
    and amaba's CUST equals CustomerIdFromSource only for MABA rows (the MBA-941 lesson).

    Returns one row: CachedCustomers, CachedFiles, OpenableFiles, UnavailableFiles.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.ApplyCustomerAttachmentsCache
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF OBJECT_ID('tempdb..#CustExt') IS NULL
        THROW 51280, N'ApplyCustomerAttachmentsCache: the caller must create and fill #CustExt.', 1;

    IF NOT EXISTS (SELECT 1 FROM #CustExt)
        THROW 51281, N'ApplyCustomerAttachmentsCache: #CustExt is empty; refusing to treat that as "no customer files" and empty the cache.', 1;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');
    IF @MabaSource IS NULL
        THROW 51282, N'ApplyCustomerAttachmentsCache: dbo.Source has no MABA row; refusing to guess which customers amaba''s CUST means.', 1;

    CREATE TABLE #Held (CUST INT NOT NULL PRIMARY KEY);
    INSERT INTO #Held (CUST)
    SELECT DISTINCT TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT)
    FROM dbo.Customers AS c
    WHERE c.SourceId = @MabaSource
      AND ISNULL(c.IsDeleted, 0) = 0
      AND TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT) IS NOT NULL;

    /* The share root as Priority writes it, with the trailing separator, so a folder that merely
       starts with the same letters (\\maba-priority\Priority\AttachmentsOld) does not count.
       Paths are normalised to '\' first. A local copy of STAGE stores the live server's name too:
       priority-test is a clone, and AttachmentShareMap swaps the root when the sync opens a file. */
    DECLARE @ShareRoot NVARCHAR(100) = N'\\maba-priority\Priority\Attachments\';

    CREATE TABLE #Shaped
    (
        CUST           INT           NOT NULL,
        EXTFILENUM     INT           NOT NULL,
        FilePath       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        FileExtension  NVARCHAR(20)  COLLATE DATABASE_DEFAULT NULL,
        Description    NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        DescriptionRaw NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        AttachedAt     DATETIME2(0)  NULL,
        /* Every text column, this one too: the MERGE compares it with the table's. */
        Unavailable    VARCHAR(16)   COLLATE DATABASE_DEFAULT NULL,
        PRIMARY KEY (CUST, EXTFILENUM)
    );

    WITH src AS
    (
        SELECT e.CUST, e.EXTFILENUM,
               Path_ = NULLIF(REPLACE(RTRIM(LTRIM(e.FilePath)), N'/', N'\'), N''),
               DescriptionRaw = NULLIF(RTRIM(e.DescriptionRaw), N''),
               e.CURDATE
        FROM #CustExt AS e
        WHERE e.CUST IN (SELECT CUST FROM #Held)
    ),
    classified AS
    (
        SELECT s.*,
               Unavailable = CASE
                                 WHEN s.Path_ IS NULL                    THEN 'NoPath'
                                 /* CUSTEXTFILE.EXTFILENAME is varchar(100): a name that fills it
                                    was cut, and its tail is not the real name. */
                                 WHEN LEN(s.Path_) >= 100                THEN 'Truncated'
                                 WHEN LEFT(s.Path_, LEN(@ShareRoot)) <> @ShareRoot
                                   OR LEN(s.Path_) = LEN(@ShareRoot)     THEN 'OffShare'
                             END
        FROM src AS s
    )
    INSERT INTO #Shaped (CUST, EXTFILENUM, FilePath, FileExtension, Description, DescriptionRaw,
                         AttachedAt, Unavailable)
    SELECT c.CUST, c.EXTFILENUM, c.Path_,
           /* An extension only for a file the sync may open: the converter keys off it. */
           CASE
               WHEN c.Unavailable IS NOT NULL                   THEN NULL
               WHEN CHARINDEX(N'.', REVERSE(c.Path_)) = 0       THEN NULL
               WHEN CHARINDEX(N'\', REVERSE(c.Path_)) < CHARINDEX(N'.', REVERSE(c.Path_)) THEN NULL
               /* "Agreement v1.signed by customer final" has no extension, only a dot. Its tail
                  would not fit NVARCHAR(20) and fail the whole refresh, for every customer; NULL
                  lets the converter report that one file as of unknown type (review of #185). */
               WHEN CHARINDEX(N'.', REVERSE(c.Path_)) - 1 > 20  THEN NULL
               ELSE LOWER(RIGHT(c.Path_, CHARINDEX(N'.', REVERSE(c.Path_)) - 1))
           END,
           dbo.fnUnreverseVisualText(LEFT(c.DescriptionRaw, 200)),
           c.DescriptionRaw,
           CASE WHEN c.CURDATE > 0 THEN dbo.fnPriorityMinutesToUtc(c.CURDATE) END,
           c.Unavailable
    FROM classified AS c;

    BEGIN TRY
        BEGIN TRAN;

        /* MERGE so a second run changes nothing, and so a description edited in Priority or a
           file re-attached under a new path is corrected in place. */
        MERGE dbo.CrmCustomerAttachments AS dest
        USING #Shaped AS src
           ON dest.CUST = src.CUST AND dest.EXTFILENUM = src.EXTFILENUM
        WHEN MATCHED AND (
                   ISNULL(dest.FilePath, N'')       <> ISNULL(src.FilePath, N'')
                OR ISNULL(dest.FileExtension, N'')  <> ISNULL(src.FileExtension, N'')
                OR ISNULL(dest.Description, N'')    <> ISNULL(src.Description, N'')
                OR ISNULL(dest.DescriptionRaw, N'') <> ISNULL(src.DescriptionRaw, N'')
                OR ISNULL(dest.Unavailable, '')     <> ISNULL(src.Unavailable, '')
                OR ISNULL(dest.AttachedAt, '19000101') <> ISNULL(src.AttachedAt, '19000101')
             )
        THEN UPDATE SET
                 dest.FilePath       = src.FilePath,
                 dest.FileExtension  = src.FileExtension,
                 dest.Description    = src.Description,
                 dest.DescriptionRaw = src.DescriptionRaw,
                 dest.AttachedAt     = src.AttachedAt,
                 dest.Unavailable    = src.Unavailable,
                 dest.FetchedAt      = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET
        THEN INSERT (CUST, EXTFILENUM, FilePath, FileExtension, Description, DescriptionRaw,
                     AttachedAt, Unavailable, FetchedAt)
             VALUES (src.CUST, src.EXTFILENUM, src.FilePath, src.FileExtension, src.Description,
                     src.DescriptionRaw, src.AttachedAt, src.Unavailable, SYSUTCDATETIME())
        /* A file Priority removed, or a customer we no longer hold, goes from the cache. Its
           conversion rows stay: harmless, and kept if the file comes back. */
        WHEN NOT MATCHED BY SOURCE
        THEN DELETE;

        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH

    SELECT
        CachedCustomers  = COUNT(DISTINCT CUST),
        CachedFiles      = COUNT(*),
        OpenableFiles    = SUM(CASE WHEN Unavailable IS NULL THEN 1 ELSE 0 END),
        UnavailableFiles = SUM(CASE WHEN Unavailable IS NOT NULL THEN 1 ELSE 0 END)
    FROM dbo.CrmCustomerAttachments;
END
GO
