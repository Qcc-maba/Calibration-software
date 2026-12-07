/*
    dbo.OrderDetailsItems.ReportApproverId                                                 MBA-1005
    ---------------------------------------------------------------------------------------------
    The user who approves the report, i.e. puts the second signature on it.

    Until MBA-1005 the second signature belonged to SecondCalibratorId. The ticket makes Calibrator 2
    a trainee who appears on the report by name only, and moves the second signature to the report
    approver (decided 06/12, Jira 38651). The approver is either Calibrator 1 (when they hold
    Users.CanApproveReports and the customer has no second-signature instruction) or another user who
    holds it.

    Written by dbo.AssignProductIdentificationData from the report screen; read by
    dbo.GetOrderDetailsDevices and dbo.SetReportDisplayOptions.

    NULL = no approver chosen yet; every existing line starts that way. Replayable.
*/
IF COL_LENGTH('dbo.OrderDetailsItems', 'ReportApproverId') IS NULL
    ALTER TABLE dbo.OrderDetailsItems ADD ReportApproverId INT NULL;
GO
