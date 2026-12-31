/*
    dbo.RefreshCustomerAttachmentsCache                                                 MBA-804
    ---------------------------------------------------------------------------------------------
    Fills dbo.CrmCustomerAttachments from Priority's CUSTEXTFILE (the files on the customer form,
    CUSTNOTE = 0) over this database's Priority link (dbo.PriorityLinkedServer, MBA-1028).
    ReportArchiveSync calls it at the start of every customer-files cycle.

    Always a full refresh, in ONE round-trip: the set is ~2,000 rows (0.2 s against priority-test,
    30/12/2026), filtered on the Priority side. The other 957k CUSTEXTFILE rows are CRM-activity
    mails and must never cross the link. No incremental mode, unlike the order cache: a full pull
    is already cheaper than working out what is new.

    The shaping and the write are dbo.ApplyCustomerAttachmentsCache, which reads #CustExt.

    Returns what dbo.ApplyCustomerAttachmentsCache returns:
        CachedCustomers, CachedFiles, OpenableFiles, UnavailableFiles.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.RefreshCustomerAttachmentsCache
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* NVARCHAR and COLLATE DATABASE_DEFAULT: Priority's varchar would turn Hebrew into '?' in
       this database's collation, and the MERGE's comparisons need one collation on both sides. */
    CREATE TABLE #CustExt
    (
        CUST           INT           NOT NULL,
        EXTFILENUM     INT           NOT NULL,
        FilePath       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        DescriptionRaw NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        CURDATE        INT           NULL
    );

    /* FILESIZE is not selected: see dbo.CrmCustomerAttachments.table.sql. */
    DECLARE @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);
    EXEC dbo.BuildPriorityOpenQuery @OpenQuery = @Oq OUTPUT, @RemoteQuery = N'SELECT CUST, EXTFILENUM, EXTFILENAME, EXTFILEDES, CURDATE
           FROM amaba.dbo.CUSTEXTFILE
          WHERE CUSTNOTE = 0';
    SET @Sql = N'SELECT q.CUST, q.EXTFILENUM, q.EXTFILENAME, q.EXTFILEDES, q.CURDATE FROM ' + @Oq + N' AS q';

    INSERT INTO #CustExt (CUST, EXTFILENUM, FilePath, DescriptionRaw, CURDATE)
    EXEC sys.sp_executesql @Sql;

    EXEC dbo.ApplyCustomerAttachmentsCache;
END
GO
