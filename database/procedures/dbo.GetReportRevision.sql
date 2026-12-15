SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetReportRevision                                                               MBA-1030
    ---------------------------------------------------------------------------------------------
    Whether a report is being reissued, for the calibration wizard: the Open
    dbo.CalibrationReportRevision of one report, or no row.

    The wizard asks for every device it opens. A row switches it into correction mode: the number
    shown and printed is reportNumber (2611011/72u1), the customer's reason is shown to the
    calibrator, the calibration results are read-only, and calibrationDate - the date of the
    original calibration - is what the report keeps (dbo.GetOrderDetailsDevices returns GETDATE()
    for it, which would otherwise be saved over the real date).

    lastIssuedLevel is the highest update already issued (0 = only the original), so a screen can
    show "u2 replaces u1".

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetReportRevision
    @LoggedInUserEmail  NVARCHAR(100),
    @OrderDetailsItemId INT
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
         rv.CalibrationReportRevisionId                                         AS id
        ,rv.OrderDetailId                                                       AS orderDetailId
        ,rv.OrderDetailsItemId                                                  AS orderDetailsItemId
        ,CAST(rv.UpdateLevel AS INT)                                            AS updateLevel
        ,rv.Status                                                              AS status
        ,rv.BaseMbaReportNumber                                                 AS baseReportNumber
        ,dbo.fnReportNumberWithUpdate(rv.BaseMbaReportNumber, rv.UpdateLevel)   AS reportNumber
        ,rv.Reason                                                              AS reason
        ,rv.UpdateCause                                                         AS updateCause
        ,rv.CalibratorId                                                        AS calibratorId
        ,LTRIM(CONCAT(u.FirstName, N' ', u.LastName))                           AS calibratorName
        ,rv.CustomerPortalRequestId                                             AS customerPortalRequestId
        ,rv.BeforeActualCalibrationDate                                         AS calibrationDate
        ,rv.OpenedDate                                                          AS openedDate
        ,ISNULL((SELECT MAX(CAST(p.UpdateLevel AS INT)) FROM dbo.CalibrationReportRevision AS p
                 WHERE p.OrderDetailsItemId = rv.OrderDetailsItemId AND p.Status = N'Issued'), 0)
                                                                                AS lastIssuedLevel
    FROM dbo.CalibrationReportRevision AS rv
    LEFT JOIN dbo.Users AS u ON u.ID = rv.CalibratorId
    WHERE rv.OrderDetailsItemId = @OrderDetailsItemId
      AND rv.Status = N'Open';
END
GO
