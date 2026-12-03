/*
    dbo.OrderDetailsItems.BillingCycles                                                     MBA-984
    ---------------------------------------------------------------------------------------------
    The number of chamber cycles to bill for one order line, when a department head decides it
    differs from the number of cycles in the report (Nofar, MBA-984). It is a billing number only:
    the report, its cycles and its results never read it.

    NULL = "same as the report": the app shows the report's own cycle count, so the default follows
    the cycles if they change after the report was opened. Every existing line starts NULL, so
    nothing changes until someone sets a value. 0 is allowed (a line billed for no cycles); negative
    values are refused by the CHECK.

    Written only by dbo.SetReportDisplayOptions (@BillingCycles / @ShouldResetBillingCycles, Team
    Leader or Super Admin), read back by dbo.GetOrderDetailsDevices. Not sent to Priority yet
    (a separate ticket, per Nofar 38607). Replayable.
*/
IF COL_LENGTH('dbo.OrderDetailsItems', 'BillingCycles') IS NULL
    ALTER TABLE dbo.OrderDetailsItems
        ADD BillingCycles INT NULL
            CONSTRAINT CK_OrderDetailsItems_BillingCycles CHECK (BillingCycles >= 0);
GO
