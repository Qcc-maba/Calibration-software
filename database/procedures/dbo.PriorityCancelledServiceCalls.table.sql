/*
    dbo.PriorityCancelledServiceCalls                                                  MBA-1073
    ---------------------------------------------------------------------------------------------
    The Priority service calls (SERVCALLS.DOC) that are cancelled (CALLSTATUSES.CANCEL = 'Y'), from
    the lowest Doc any active device row holds upward. Written only by
    dbo.ReconcileCancelledServiceCalls (@Apply = 1), which rebuilds it from Priority every run.

    Why it exists: stg.MergeOrdersData must not import a cancelled call as a device row. Its source
    view (amaba.dbo.vwGetOrders_WorkPlan_Full_new) does not filter cancelled calls, so while an order
    is inside the sync window the dead call and its replacement both arrive in stg.stg_Orders and
    both became rows: 14 devices on PROD were listed twice this way (2026-12-06). The merge filters
    its source against this table.

    About 6,100 rows on PROD (cancelled calls with DOC >= 2403133, 2026-12-06).
*/
/*
    QUOTED_IDENTIFIER / ANSI_NULLS must be ON: set explicitly so the object does not depend on the
    client that deploys it (sqlcmd defaults QUOTED_IDENTIFIER to OFF). Same convention as
    dbo.PriorityCalibrationStatusFetch.table.sql.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.PriorityCancelledServiceCalls', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.PriorityCancelledServiceCalls
    (
        Doc          INT           NOT NULL,
        FirstSeenAt  DATETIME2(3)  NOT NULL
            CONSTRAINT DF_PriorityCancelledServiceCalls_FirstSeenAt DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_PriorityCancelledServiceCalls PRIMARY KEY CLUSTERED (Doc)
    );
END
GO
