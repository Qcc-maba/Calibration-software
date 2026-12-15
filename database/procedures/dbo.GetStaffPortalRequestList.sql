SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetStaffPortalRequestList                                                       MBA-1030
    ---------------------------------------------------------------------------------------------
    The MBA side of the portal requests: every customer's requests, newest first, for the staff
    "Customer requests" screen.

    Until MBA-1030 customers could file requests (dbo.CreateCustomerPortalRequest) and read their
    own (dbo.GetCustomerPortalRequestList), but nothing on the MBA side read them at all - the
    staff screen ran on mock data. This is its list.

    Codes, not labels: requestType, status and updateCause are returned as stored and translated by
    the app (he/en), so this file holds no Hebrew literal for sqlcmd to mangle.

    Dates are UTC (the table's SYSUTCDATETIME defaults); the app converts for display.

    @Status / @RequestType / @CustomerPortalRequestId are optional filters (the last one serves the
    request dialog). Readable by any active MBA user (not a Customer
    role): customer support answers the phone about these too. Deciding is limited separately, in
    dbo.DecideReportUpdateRequest.

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetStaffPortalRequestList
    @LoggedInUserEmail NVARCHAR(100),
    @Status            NVARCHAR(20) = NULL,
    @RequestType       NVARCHAR(40) = NULL,
    @CustomerPortalRequestId BIGINT = NULL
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
         r.CustomerPortalRequestId                              AS id
        ,r.RequestType                                          AS requestType
        ,r.Status                                               AS status
        ,r.CustomerId                                           AS customerId
        ,c.CustomerName                                         AS customerName
        ,c.CustomerIdFromSource                                 AS customerNumber
        ,r.SubmittedByEmail                                     AS submittedByEmail
        ,r.CreatedDate                                          AS createdDate
        ,r.Reason                                               AS reason
        ,r.Notes                                                AS notes
        ,wp.OrderNumber                                         AS orderNumber
        ,itm.ItemCount                                          AS itemCount
        ,itm.ReportNumbers                                      AS mbaReportNumbers
        ,r.UpdateCause                                          AS updateCause
        ,r.IsBillable                                           AS isBillable
        ,LTRIM(CONCAT(dec.FirstName, N' ', dec.LastName))       AS decidedByName
        ,r.DecidedDate                                          AS decidedDate
        ,r.ResolvedDate                                         AS resolvedDate
        ,r.ResolutionNotes                                      AS resolutionNotes
    FROM dbo.CustomerPortalRequest AS r
    LEFT JOIN dbo.Customers      AS c   ON c.CustomerId        = r.CustomerId
    LEFT JOIN dbo.OrderWorkPlans AS wp  ON wp.OrderWorkPlanId  = r.OrderWorkPlanId
    LEFT JOIN dbo.Users          AS dec ON dec.ID              = r.DecidedByUserId
    OUTER APPLY
    (
        SELECT COUNT(*) AS ItemCount,
               /* NVARCHAR(MAX): over NVARCHAR(100) STRING_AGG stops at 8000 bytes (error 9829) and
                  one large request would fail the whole list (review of PR #132) */
               STRING_AGG(CAST(i.MbaReportNumber AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY i.MbaReportNumber) AS ReportNumbers
        FROM dbo.CustomerPortalRequestItem AS i
        WHERE i.CustomerPortalRequestId = r.CustomerPortalRequestId
    ) AS itm
    WHERE r.IsDeleted = 0
      AND (@Status      IS NULL OR r.Status      = @Status)
      AND (@RequestType IS NULL OR r.RequestType = @RequestType)
      AND (@CustomerPortalRequestId IS NULL OR r.CustomerPortalRequestId = @CustomerPortalRequestId)
    ORDER BY r.CreatedDate DESC, r.CustomerPortalRequestId DESC;
END
GO
