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

    Called with @CustomerPortalRequestId (every item of a request) or @CustomerPortalRequestItemId
    (one item - the calibrator's /report-update/<item> link); one of them is required (52041).
    customerPortalRequestId and requestType are returned so the link can tell which request it is.

    OrderDetailsItemId alone is not unique (database/CLAUDE.md): the live row on the request's
    customer's order is taken, then the one carrying the request's report number - the same choice
    as dbo.DecideReportUpdateRequest.

    52040  the caller is not an active MBA user
    52041  neither a request nor an item was named
*/
CREATE OR ALTER PROCEDURE dbo.GetStaffPortalRequestItems
    @LoggedInUserEmail       NVARCHAR(100),
    @CustomerPortalRequestId     BIGINT = NULL,
    @CustomerPortalRequestItemId BIGINT = NULL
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

    IF @CustomerPortalRequestId IS NULL AND @CustomerPortalRequestItemId IS NULL
        THROW 52041, 'Name a request or a request item.', 1;

    SELECT
         i.CustomerPortalRequestItemId                                AS id
        ,i.CustomerPortalRequestId                                    AS customerPortalRequestId
        ,req.RequestType                                              AS requestType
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
        /* active AND able to open the calibration wizard - dbo.DecideReportUpdateRequest's rule */
        ,CAST(CASE WHEN orig.IsActive = 1
                    AND origRole.UserRoleName IN (N'Calibrator', N'TeamLeader', N'LogisticsManager',
                                                  N'OperationManager', N'SuperAdmin')
                   THEN 1 ELSE 0 END AS BIT)                          AS isOriginalCalibratorActive
        ,i.AssignedCalibratorId                                       AS assignedCalibratorId
        ,LTRIM(CONCAT(asg.FirstName, N' ', asg.LastName))             AS assignedCalibratorName
    FROM dbo.CustomerPortalRequestItem AS i
    INNER JOIN dbo.CustomerPortalRequest AS req
        ON req.CustomerPortalRequestId = i.CustomerPortalRequestId AND req.IsDeleted = 0
    OUTER APPLY
    (
        SELECT TOP (1) x.OrderDetailId, x.MbaReportNumber, x.SerialNumber, x.ActualCalibrationDate,
                       x.MainCalibratorId
        FROM dbo.OrderDetailsItems AS x
        LEFT JOIN dbo.OrderDetails   AS xd ON xd.OrderDetailId   = x.OrderDetailId
        LEFT JOIN dbo.OrderWorkPlans AS xw ON xw.OrderWorkPlanId = xd.OrderWorkPlanId
        WHERE x.OrderDetailsItemId = i.OrderDetailsItemId
        ORDER BY ISNULL(x.IsDeleted, 0),
                 CASE WHEN xw.CustomerId = req.CustomerId THEN 0 ELSE 1 END,
                 CASE WHEN x.MbaReportNumber = i.MbaReportNumber THEN 0 ELSE 1 END,
                 x.OrderDetailId DESC
    ) AS it
    LEFT JOIN dbo.OrderDetails   AS od   ON od.OrderDetailId   = it.OrderDetailId
    LEFT JOIN dbo.OrderWorkPlans AS wp   ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    LEFT JOIN dbo.Users          AS orig ON orig.ID            = it.MainCalibratorId
    LEFT JOIN dbo.UserRoles      AS origRole ON origRole.UserRoleId = orig.UserRoleId
    LEFT JOIN dbo.Users          AS asg  ON asg.ID             = i.AssignedCalibratorId
    WHERE (@CustomerPortalRequestId     IS NULL OR i.CustomerPortalRequestId     = @CustomerPortalRequestId)
      AND (@CustomerPortalRequestItemId IS NULL OR i.CustomerPortalRequestItemId = @CustomerPortalRequestItemId)
    ORDER BY i.CustomerPortalRequestItemId;
END
GO
