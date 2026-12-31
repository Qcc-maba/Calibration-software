/*
    dbo.CrmCustomerInstructions                                                        MBA-804
    ---------------------------------------------------------------------------------------------
    Local cache of each customer's "הוראות טכניות" tab in Priority (amaba.dbo.MBA_CUSTOMERSTEXT),
    the standing instructions the coordinators actually maintain. Filled by
    dbo.RefreshCustomerInstructionsCache, read by dbo.GetCustomerRemarksForCustomers, which serves
    the "client remark" column of the coordinator table and the calibrator's identification screen
    alike, so both show the same text.

    Why a cache: dbo.GetCustomerTechnicalInstructionsFromPriority reads Priority live, one customer
    per call. Fine for one screen, wrong for a grid row: a page of 50 orders would be 50 linked-server
    round trips. Same reasoning as dbo.CrmOrderInstructions (MBA-792), and the same shape: the HTML
    kept compressed, the plain text rendered once by dbo.fnStripHtml when the cache fills, never per
    request.

    Size on priority-test 30/12/2026: 782,167 lines, 4,172 customers, ~46 MB of HTML. The largest
    customer has 2,510 lines (152 KB of HTML, 2.5 KB of text after the strip, 1.3 s to strip).

    The fingerprint (LineCount, ByteCount, Checksum) is computed on the Priority side by the refresh,
    for every customer in one ~5 s query; a customer's lines cross the link only when it changed.
    Priority keeps no change date for this text, so there is nothing better to compare.

    A customer whose tab is empty has no row. The read procedure then falls back to CustomerRemarks.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CrmCustomerInstructions', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CrmCustomerInstructions
    (
        CUST              INT             NOT NULL,  /* = Customers.CustomerIdFromSource (MABA)    */
        LineCount         INT             NOT NULL,  /* fingerprint, from Priority                 */
        ByteCount         BIGINT          NOT NULL,  /* fingerprint                                */
        [Checksum]        INT             NOT NULL,  /* fingerprint: CHECKSUM_AGG of the lines     */
        InstructionsZ     VARBINARY(MAX)  NULL,      /* COMPRESS of the reassembled HTML           */
        InstructionsText  NVARCHAR(MAX)   NULL,      /* dbo.fnStripHtml of it; NULL = nothing left */
        FetchedAt         DATETIME2(3)    NOT NULL
            CONSTRAINT DF_CrmCustomerInstructions_FetchedAt DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_CrmCustomerInstructions PRIMARY KEY CLUSTERED (CUST)
    );
END
GO
