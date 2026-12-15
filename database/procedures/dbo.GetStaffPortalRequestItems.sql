SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetStaffPortalRequestItems                                                      MBA-1030
    ---------------------------------------------------------------------------------------------
    The reports (or devices) inside one portal request, for the staff request dialog: what the
    customer asked about, the report's original calibrator, and who was assigned to reissue it.

    The original calibrator is OrderDetailsItems.MainCalibratorId (Calibrator 1, who signed the
    report). isOriginalCalibratorActive tells the dialog when Operations must choose someone else
    before deciding (dbo.DecideReportUpdateRequest refuses with 52034 otherwise).

    OrderDetailsItemId alone is not unique (database/CLAUDE.md), so the live row is taken.

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetStaffPortalRequestItems
    @LoggedInUserEmail       NVARCHAR(100),
    @CustomerPortalRequestId BIGINT
AS
BEGIN
    SET NOCOUNT ON;

    IF NOT EXISTS (SELECT 1
                   FROM dbo.Users AS u
                   INNER JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
                   WHERE LOWER(LTRIM(RTRIM(u.Email))) = LOWER(LTRIM(RTRIM(@LoggedInUserEmail)))
                     AND u.IsActive = 1
                     AND ur.UserRoleName <> N'Customer')
        THROW 52040, 'Only active MBA staff may read customer requests.', 1;

    SELECT
         i.CustomerPortalRequestItemId                                AS id
        ,i.OrderDetailsItemId                                         AS orderDetailsItemId
        ,it.OrderDetailId                                             AS orderDetailId
        ,od.OrderWorkPlanId                                           AS orderWorkPlanId
        ,wp.OrderNumber                                               AS orderNumber
        ,COALESCE(NULLIF(it.MbaReportNumber, N''), i.MbaReportNumber) AS mbaReportNumber
        ,COALESCE(NULLIF(it.SerialNumber, N''), i.SerialNumber)       AS serialNumber
        ,od.PartName                                                  AS deviceDescription
        ,it.ActualCalibrationDate                                     AS calibrationDate
        ,it.MainCalibratorId                                          AS originalCalibratorId
        ,LTRIM(CONCAT(orig.FirstName, N' ', orig.LastName))           AS originalCalibratorName
        ,CAST(ISNULL(orig.IsActive, 0) AS BIT)                        AS isOriginalCalibratorActive
        ,i.AssignedCalibratorId                                       AS assignedCalibratorId
        ,LTRIM(CONCAT(asg.FirstName, N' ', asg.LastName))             AS assignedCalibratorName
    FROM dbo.CustomerPortalRequestItem AS i
    OUTER APPLY
    (
        SELECT TOP (1) x.OrderDetailId, x.MbaReportNumber, x.SerialNumber, x.ActualCalibrationDate,
                       x.MainCalibratorId
        FROM dbo.OrderDetailsItems AS x
        WHERE x.OrderDetailsItemId = i.OrderDetailsItemId
        ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC
    ) AS it
    LEFT JOIN dbo.OrderDetails   AS od   ON od.OrderDetailId   = it.OrderDetailId
    LEFT JOIN dbo.OrderWorkPlans AS wp   ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    LEFT JOIN dbo.Users          AS orig ON orig.ID            = it.MainCalibratorId
    LEFT JOIN dbo.Users          AS asg  ON asg.ID             = i.AssignedCalibratorId
    WHERE i.CustomerPortalRequestId = @CustomerPortalRequestId
    ORDER BY i.CustomerPortalRequestItemId;
END
GO
