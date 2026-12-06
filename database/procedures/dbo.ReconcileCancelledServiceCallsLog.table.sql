/*
    dbo.ReconcileCancelledServiceCallsLog                                              MBA-1073
    ---------------------------------------------------------------------------------------------
    One row per applied run of dbo.ReconcileCancelledServiceCalls, and one per failed run inside the
    hourly stg.MergeOrdersData (which swallows the error so the sync goes on).

    Why it exists (PR #93 review): the hourly run is @Quiet, so without this the rows it only
    reports (Review-*, Wait-OtherLine) were reported nowhere, and a Priority read that kept failing
    would leave the cancelled-call list stale with nobody noticing.

    Read it with:
        SELECT TOP (24) * FROM dbo.ReconcileCancelledServiceCallsLog ORDER BY LogId DESC;
    Rows older than 90 days are pruned by the procedure.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.ReconcileCancelledServiceCallsLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.ReconcileCancelledServiceCallsLog
    (
        LogId                      INT IDENTITY(1,1) NOT NULL,
        RanAt                      DATETIME2(3)   NOT NULL
            CONSTRAINT DF_ReconcileCancelledServiceCallsLog_RanAt DEFAULT (SYSUTCDATETIME()),
        CancelledInPriority        INT            NULL,
        ActiveRowsOnCancelledCall  INT            NULL,
        Repointed                  INT            NULL,
        Retired                    INT            NULL,
        Waiting                    INT            NULL,
        Review                     INT            NULL,
        CacheAdded                 INT            NULL,
        CacheRemoved               INT            NULL,
        ReviewRows                 NVARCHAR(4000) NULL,   /* Action:OrderDetailId/OrderDetailsItemId:Doc, ... */
        Error                      NVARCHAR(4000) NULL,
        CONSTRAINT PK_ReconcileCancelledServiceCallsLog PRIMARY KEY CLUSTERED (LogId)
    );
END
GO
