/*
    Clear the date of calibrator and equipment rows that are on no car                 MBA-1046
    ---------------------------------------------------------------------------------------------
    Why: a row on no car means "on the order, not on a car yet" and has no day (decision
    2026-12-15, Jira MBA-1046 39001). Until then dbo.RemoveCarAssignment and
    dbo.AssignCalibratorsToOrder put a person's last row back on no car KEEPING its date, and no-car
    assignments from the dialog got the dialog's date. The date kept them "busy" on a day their
    order had no car there: the calibrators dialog (Eyal's retest 38953, LA26104807 / נופר on 15.12),
    dbo.GetAllCalibrators, the customer's upcoming date and the approval e-mail all read it.
    Measured 2026-12-15: STAGE 12 calibrator rows (7 orders, 10 on a day without a car) and 7
    equipment rows; PROD 1 calibrator row.

    What: AssigmentDate = NULL on every live row of an active order with CarId NULL, in
    dbo.CalibratorsToWorkPlan and dbo.MeasurementDevicesToOrderHeaders. Nothing else changes.

    @Apply = 0 (default) lists the rows and rolls back. @Apply = 1 commits. Idempotent: a second run
    finds nothing. Save the dry run's output before applying: it is the undo source (Id + old date).
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

DECLARE @Changed TABLE (Tbl NVARCHAR(40), Id INT, OrderNumber NVARCHAR(20), PersonOrDevice INT, OldDate DATE);

BEGIN TRANSACTION;

UPDATE ca SET AssigmentDate = NULL, UpdatedDate = GETDATE()
OUTPUT N'CalibratorsToWorkPlan', inserted.CalibratorsToWorkPlanId, NULL, inserted.CalibratorId, CAST(deleted.AssigmentDate AS DATE) INTO @Changed
FROM dbo.CalibratorsToWorkPlan AS ca
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = ca.OrderWorkPlanId AND wp.IsCancelled = 0
WHERE ca.IsDeleted = 0 AND ca.CarId IS NULL AND ca.AssigmentDate IS NOT NULL;

UPDATE md SET AssigmentDate = NULL, UpdatedDate = GETDATE()
OUTPUT N'MeasurementDevicesToOrderHeaders', inserted.MeasurementDevicesToOrderHeadersId, NULL, inserted.MeasurementDeviceId, CAST(deleted.AssigmentDate AS DATE) INTO @Changed
FROM dbo.MeasurementDevicesToOrderHeaders AS md
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = md.OrderWorkPlanId AND wp.IsCancelled = 0
WHERE md.IsDeleted = 0 AND md.CarId IS NULL AND md.AssigmentDate IS NOT NULL;

UPDATE ch SET OrderNumber = RTRIM(wp.OrderNumber)
FROM @Changed AS ch
LEFT JOIN dbo.CalibratorsToWorkPlan AS ca ON ch.Tbl = N'CalibratorsToWorkPlan' AND ca.CalibratorsToWorkPlanId = ch.Id
LEFT JOIN dbo.MeasurementDevicesToOrderHeaders AS md ON ch.Tbl = N'MeasurementDevicesToOrderHeaders' AND md.MeasurementDevicesToOrderHeadersId = ch.Id
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = COALESCE(ca.OrderWorkPlanId, md.OrderWorkPlanId);

IF @Apply = 1 COMMIT; ELSE ROLLBACK;

SELECT IIF(@Apply = 1, N'cleared', N'would clear (dry run)') AS Result, Tbl, Id, OrderNumber, PersonOrDevice, OldDate
FROM @Changed ORDER BY Tbl, OrderNumber, Id;
