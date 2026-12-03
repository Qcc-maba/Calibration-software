/*
    dbo.OrderDetailsItems.BillingCycles                                                     MBA-984
    ---------------------------------------------------------------------------------------------
    The number of chamber cycles to bill for one order line, when a department head decides it
    differs from the number of cycles in the report (Nofar, MBA-984). It is a billing number only:
    the report, its cycles and its results never read it.

    NULL = "same as the report": the app shows the report's own cycle count, so the default follows
    the cycles if they change after the report was opened. Every existing line starts NULL, so
    nothing changes until someone sets a value. 0 is allowed (a line billed for no cycles). The
    CHECK keeps it between 0 and 1000, the app's MAX_BILLING_CYCLES, so a typo (5000 for 50) cannot
    become a billing number (review of CS PR #89).

    Written only by dbo.SetReportDisplayOptions (@BillingCycles / @ShouldResetBillingCycles, Team
    Leader or Super Admin), read back by dbo.GetOrderDetailsDevices. Not sent to Priority yet
    (a separate ticket, per Nofar 38607). Replayable, also over the first STAGE version of this
    file (2026-12-03), whose CHECK had no upper limit.
*/
IF COL_LENGTH('dbo.OrderDetailsItems', 'BillingCycles') IS NULL
    ALTER TABLE dbo.OrderDetailsItems
        ADD BillingCycles INT NULL
            CONSTRAINT CK_OrderDetailsItems_BillingCycles CHECK (BillingCycles BETWEEN 0 AND 1000);
GO

IF EXISTS (SELECT 1 FROM sys.check_constraints
           WHERE name = 'CK_OrderDetailsItems_BillingCycles'
             AND parent_object_id = OBJECT_ID('dbo.OrderDetailsItems')
             AND definition NOT LIKE '%1000%')
    ALTER TABLE dbo.OrderDetailsItems DROP CONSTRAINT CK_OrderDetailsItems_BillingCycles;
GO

IF NOT EXISTS (SELECT 1 FROM sys.check_constraints
               WHERE name = 'CK_OrderDetailsItems_BillingCycles'
                 AND parent_object_id = OBJECT_ID('dbo.OrderDetailsItems'))
    ALTER TABLE dbo.OrderDetailsItems WITH CHECK
        ADD CONSTRAINT CK_OrderDetailsItems_BillingCycles CHECK (BillingCycles BETWEEN 0 AND 1000);
GO
