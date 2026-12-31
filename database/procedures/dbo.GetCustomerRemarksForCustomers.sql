/*
    dbo.GetCustomerRemarksForCustomers                                                  MBA-804
    ---------------------------------------------------------------------------------------------
    The "client remark" text of several customers at once: the coordinator table asks for the
    customers of one page in a single call, and the calibrator's identification screen asks for
    one. Both get the same text from here, so the two screens never disagree.

    The text is the customer's "הוראות טכניות" tab in Priority, which the coordinators maintain,
    as cached and stripped to plain text in dbo.CrmCustomerInstructions. When a customer has
    nothing there, the remark from dbo.CustomerRemarks (Priority's CUSTOMERSTEXT, synced hourly)
    is used instead. RemarkSource says which one it is.

    Served entirely from local tables: never a linked-server call per request. That is the point,
    compared with dbo.GetCustomerTechnicalInstructionsFromPriority, which reads Priority live for
    one customer and stays only until the app moves off it.

    A customer with no remark from either source is NOT returned; the caller treats "absent" as
    "no remark", as with dbo.GetCustomerAttachmentCounts.

    The text is the whole remark; the grid shortens it, the pop-up shows it all. Separate lines of
    the original arrive joined by " | ", as in the order instructions column (dbo.fnStripHtml).

    Param:   @CustomerIds NVARCHAR(MAX)  CSV of Customers.CustomerId (required; empty returns nothing)
    Returns: CustomerId, RemarkText, RemarkSource ('PriorityInstructions' | 'CustomerRemarks')
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.GetCustomerRemarksForCustomers
    @CustomerIds NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');

    /* dbo.ParseCSVToTable reads an empty piece as 0, which is no customer. */
    DECLARE @Wanted TABLE (CustomerId INT PRIMARY KEY);
    IF NULLIF(LTRIM(RTRIM(@CustomerIds)), N'') IS NOT NULL
        INSERT INTO @Wanted (CustomerId)
        SELECT DISTINCT Value FROM dbo.ParseCSVToTable(@CustomerIds) WHERE Value > 0;

    SELECT x.CustomerId, x.RemarkText, x.RemarkSource
    FROM (
        SELECT c.CustomerId,
               RemarkText   = COALESCE(ci.InstructionsText, cr.RemarkText),
               RemarkSource = CASE
                                  WHEN ci.InstructionsText IS NOT NULL THEN 'PriorityInstructions'
                                  WHEN cr.RemarkText IS NOT NULL       THEN 'CustomerRemarks'
                              END
        FROM @Wanted AS w
        JOIN dbo.Customers AS c ON c.CustomerId = w.CustomerId AND ISNULL(c.IsDeleted, 0) = 0
        /* Priority's tab is amaba's, keyed by CUST = CustomerIdFromSource on MABA rows only
           (MBA-941): a SEPHARM or Gefen customer with the same number is someone else. */
        LEFT JOIN dbo.CrmCustomerInstructions AS ci
               ON c.SourceId = @MabaSource
              AND ci.CUST = TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT)
        OUTER APPLY (
            /* Nearly always plain text; 2 rows carry markup (local copy of STAGE, 30/12/2026).
               The strip runs only on those, so the page does not pay for it per row. */
            SELECT TOP (1)
                   RemarkText = NULLIF(LTRIM(RTRIM(
                                    CASE WHEN r.CustomerRemark LIKE N'%<%>%'
                                         THEN dbo.fnStripHtml(r.CustomerRemark)
                                         ELSE r.CustomerRemark
                                    END)), N'')
            FROM dbo.CustomerRemarks AS r
            WHERE r.CustomerId = c.CustomerId
              AND ISNULL(r.IsDeleted, 0) = 0
              AND NULLIF(LTRIM(RTRIM(r.CustomerRemark)), N'') IS NOT NULL
            ORDER BY r.UpdatedDate DESC
        ) AS cr
    ) AS x
    WHERE x.RemarkText IS NOT NULL
    ORDER BY x.CustomerId;
END
GO
