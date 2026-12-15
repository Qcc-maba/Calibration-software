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
    show "u2 replaces u1" - counted like dbo.DecideReportUpdateRequest counts levels, over the
    issued revisions and the archived files (dbo.CalibrationReportFile), review of PR #134.

    MBA-1030 part 3: @CalibrationReportRevisionId reads that one correction, Open or Issued - a Send
    names the correction it was built for, and its later steps (the approver's H2, a retried step)
    still find it once the update has been issued. Without it, only the Open correction.

    @OrderDetailId narrows to the exact report row: OrderDetailsItemId alone is not unique
    (database/CLAUDE.md). Without it, any row with that item id.

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetReportRevision
    @LoggedInUserEmail  NVARCHAR(100),
    @OrderDetailsItemId          INT,
    @OrderDetailId               INT = NULL,
    @CalibrationReportRevisionId INT = NULL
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
        ,ISNULL((SELECT MAX(lv)
                 FROM (SELECT MAX(CAST(p.UpdateLevel AS INT)) AS lv
                       FROM dbo.CalibrationReportRevision AS p
                       WHERE p.OrderDetailId = rv.OrderDetailId AND p.OrderDetailsItemId = rv.OrderDetailsItemId
                         AND p.Status = N'Issued'
                       UNION ALL
                       SELECT MAX(CAST(f.UpdateLevel AS INT))
                       FROM dbo.CalibrationReportFile AS f
                       WHERE f.OrderDetailsItemId = rv.OrderDetailsItemId AND f.IsDeleted = 0) AS levels), 0)
                                                                                AS lastIssuedLevel
    FROM dbo.CalibrationReportRevision AS rv
    LEFT JOIN dbo.Users AS u ON u.ID = rv.CalibratorId
    WHERE rv.OrderDetailsItemId = @OrderDetailsItemId
      AND (@OrderDetailId IS NULL OR rv.OrderDetailId = @OrderDetailId)
      AND (   (@CalibrationReportRevisionId IS NULL AND rv.Status = N'Open')
           OR (rv.CalibrationReportRevisionId = @CalibrationReportRevisionId AND rv.Status IN (N'Open', N'Issued')));
END
GO
