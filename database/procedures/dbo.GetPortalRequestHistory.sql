SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetPortalRequestHistory                                                         MBA-1030
    ---------------------------------------------------------------------------------------------
    The history of one portal request, oldest first: the submission, then every decision and status
    change from dbo.CustomerPortalRequestEvent.

    The submission is not an event row - it is the request's own CreatedDate and SubmittedByEmail -
    so it is returned here as the first entry, eventType 'Submitted', with the customer's reason.

    actorName is the MBA user's name; a customer's action shows their e-mail address instead.
    Codes, not labels (see dbo.GetStaffPortalRequestList). Dates are UTC.

    52040  the caller is not an active MBA user
*/
CREATE OR ALTER PROCEDURE dbo.GetPortalRequestHistory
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

    SELECT id, eventType, fromStatus, toStatus, updateCause, notes, actorName, createdDate
    FROM
    (
        SELECT CAST(0 AS BIGINT)         AS id,
               N'Submitted'              AS eventType,
               CAST(NULL AS NVARCHAR(20)) AS fromStatus,
               N'New'                    AS toStatus,
               CAST(NULL AS NVARCHAR(20)) AS updateCause,
               r.Reason                  AS notes,
               r.SubmittedByEmail        AS actorName,
               r.CreatedDate             AS createdDate
        FROM dbo.CustomerPortalRequest AS r
        WHERE r.CustomerPortalRequestId = @CustomerPortalRequestId
          AND r.IsDeleted = 0

        UNION ALL

        SELECT e.CustomerPortalRequestEventId,
               e.EventType,
               e.FromStatus,
               e.ToStatus,
               e.UpdateCause,
               e.Notes,
               COALESCE(NULLIF(LTRIM(CONCAT(u.FirstName, N' ', u.LastName)), N''), e.ActorEmail),
               e.CreatedDate
        FROM dbo.CustomerPortalRequestEvent AS e
        INNER JOIN dbo.CustomerPortalRequest AS r
            ON r.CustomerPortalRequestId = e.CustomerPortalRequestId AND r.IsDeleted = 0
        LEFT JOIN dbo.Users AS u ON u.ID = e.UserId
        WHERE e.CustomerPortalRequestId = @CustomerPortalRequestId
    ) AS h
    ORDER BY createdDate, id;
END
GO
