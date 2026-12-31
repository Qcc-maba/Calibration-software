/*
    dbo.GetCustomerAttachmentCounts                                                     MBA-804
    ---------------------------------------------------------------------------------------------
    How many files each customer has on its Priority customer form. Drives the file button of the
    "client remark" column on the coordinator table. The customer-level twin of
    dbo.GetOrderAttachmentCounts (MBA-930).

    Built for the GRID: pass the customers of the page being rendered as one CSV and call it once
    per page, never once per row. NULL returns every customer that has a file.

    A customer with no files is NOT returned; the caller treats "absent" as zero.

    UnavailableFiles is the part of FileCount that can never be opened (attached from a user's own
    drive or another server, a truncated path, no path). On PROD 30/12/2026 that is 1,353 of 1,982
    files, so FileCount > 0 alone does not mean there is anything to open: ServableFiles says that.

    Param:   @CustomerIds NVARCHAR(MAX) = NULL   CSV of Customers.CustomerId; NULL = all
    Returns: CustomerId, CustomerCode, FileCount, ServableFiles, UnavailableFiles
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.GetCustomerAttachmentCounts
    @CustomerIds NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');

    /* dbo.ParseCSVToTable is the house splitter. It reads an empty piece ('1,,3') as 0, which is
       no customer, hence Value > 0. */
    DECLARE @Wanted TABLE (CustomerId INT PRIMARY KEY);

    IF NULLIF(LTRIM(RTRIM(@CustomerIds)), N'') IS NOT NULL
        INSERT INTO @Wanted (CustomerId)
        SELECT DISTINCT Value FROM dbo.ParseCSVToTable(@CustomerIds) WHERE Value > 0;

    DECLARE @Filtered BIT = CASE WHEN NULLIF(LTRIM(RTRIM(@CustomerIds)), N'') IS NOT NULL THEN 1 ELSE 0 END;

    /* amaba's CUST is CustomerIdFromSource only on MABA rows (MBA-941): another source's customer
       with the same number is someone else. */
    SELECT
         c.CustomerId
        ,c.CustomerCode
        ,FileCount        = COUNT(*)
        ,ServableFiles    = SUM(CASE WHEN a.Unavailable IS NULL THEN 1 ELSE 0 END)
        ,UnavailableFiles = SUM(CASE WHEN a.Unavailable IS NOT NULL THEN 1 ELSE 0 END)
    FROM dbo.Customers AS c
    JOIN dbo.CrmCustomerAttachments AS a
      ON a.CUST = TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT)
    WHERE c.SourceId = @MabaSource
      AND ISNULL(c.IsDeleted, 0) = 0
      AND (@Filtered = 0 OR c.CustomerId IN (SELECT CustomerId FROM @Wanted))
    GROUP BY c.CustomerId, c.CustomerCode
    ORDER BY c.CustomerId;
END
GO
