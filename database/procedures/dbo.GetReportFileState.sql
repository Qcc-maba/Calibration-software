SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetReportFileState                                                              MBA-1030
    ---------------------------------------------------------------------------------------------
    Which report file of one device is current, for the app (review of app PR #299):
      - the staff report links open the latest ISSUED version (an update's report-u<N>.pdf is
        uploaded at the calibrator's Send, before the approver signs, and stays in S3 if the
        request is cancelled - S3 alone cannot tell an issued version from a pending one);
      - the app refuses to write the original report.pdf once an update is issued, and an update's
        report-u<N>.pdf unless that correction is Open (a delayed Send must not replace an issued
        update, nor an old cancelled u1 the next u1).

    Keyed on the order number and the item, as the S3 paths are: an item id can repeat across
    order lines, so a version counts only when its file is under this order.

    Returns one row:
        issuedLevel       the highest app-issued update (0 = only the original)
        issuedStorageKey  its file, or NULL
        openLevel         the level of the Open correction, or NULL
        openRevisionId    its id, or NULL
        isApproverFirst   1 when the caller is the report's approver (not its main calibrator) and the
                          open correction has no first signature yet - their Send would come before the
                          calibrator's, so the app refuses its PDF before anything is written (52048)

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetReportFileState
    @LoggedInUserEmail  NVARCHAR(100),
    @OrderNumber        NVARCHAR(100),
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
        THROW 52040, 'Only active MBA staff may read report files.', 1;

    DECLARE @Prefix NVARCHAR(300) = CONCAT(N'orders/', @OrderNumber, N'/reports/', @OrderDetailsItemId, N'/report-u');
    DECLARE @CallerId INT =
        (SELECT TOP (1) u.ID FROM dbo.Users AS u
         WHERE LOWER(LTRIM(RTRIM(u.Email))) = LOWER(LTRIM(RTRIM(@LoggedInUserEmail))) AND u.IsActive = 1
         ORDER BY u.ID);

    SELECT
         ISNULL(iss.UpdateLevel, 0) AS issuedLevel
        ,iss.StorageKey             AS issuedStorageKey
        ,opn.UpdateLevel            AS openLevel
        ,opn.RevisionId             AS openRevisionId
        ,CAST(IIF(opn.RevisionId IS NOT NULL AND opn.FirstSignedDate IS NULL
                  AND opn.ApproverId = @CallerId AND opn.ApproverId <> ISNULL(opn.MainId, -1), 1, 0) AS BIT)
                                    AS isApproverFirst
    FROM (SELECT 1 AS one) AS x
    OUTER APPLY (SELECT TOP (1) CAST(f.UpdateLevel AS INT) AS UpdateLevel, f.StorageKey
                 FROM dbo.CalibrationReportFile AS f
                 WHERE f.OrderDetailsItemId = @OrderDetailsItemId
                   AND f.SourceKind = 1 AND f.Variant = N'' AND f.UpdateLevel > 0 AND f.IsDeleted = 0
                   AND f.StorageKey = CONCAT(@Prefix, f.UpdateLevel, N'.pdf')
                 ORDER BY f.UpdateLevel DESC) AS iss
    OUTER APPLY (SELECT TOP (1) CAST(rv.UpdateLevel AS INT) AS UpdateLevel, rv.CalibrationReportRevisionId AS RevisionId,
                        rv.FirstSignedDate, NULLIF(x.ReportApproverId, 0) AS ApproverId, x.MainCalibratorId AS MainId
                 FROM dbo.CalibrationReportRevision AS rv
                 INNER JOIN dbo.OrderDetailsItems AS x
                     ON x.OrderDetailId = rv.OrderDetailId AND x.OrderDetailsItemId = rv.OrderDetailsItemId
                 INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId = rv.OrderDetailId
                 INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
                 WHERE rv.OrderDetailsItemId = @OrderDetailsItemId
                   AND rv.Status = N'Open'
                   AND wp.OrderNumber = @OrderNumber
                 ORDER BY rv.CalibrationReportRevisionId DESC) AS opn;
END
GO
