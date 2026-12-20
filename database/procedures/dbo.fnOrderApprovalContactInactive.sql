SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.fnOrderApprovalContactInactive                                                 MBA-1085
    ---------------------------------------------------------------------------------------------
    Has the contact an order-approval link was sent to been deactivated since? An approve/reject
    link is a token in a URL, not a portal session, so the session check does not cover it. The
    ticket's decision: a link sent to a contact who is now inactive is refused, like a sign-in.

    Used by dbo.GetOrderApprovalRequestByToken (the page) and dbo.ResolveOrderApprovalRequest (the
    answer), so the two cannot disagree.

    The rule:
      * The request names its contact (CustomerContactId): inactive when that row is inactive or
        deleted. The approval is about one customer's order, so another customer's active row for
        the same address does not keep it open.
      * No contact id on the request: inactive when the address it went to has contact rows and
        none of them is active. An address that is no contact at all (typed in by hand) is not
        refused - there is nothing in Priority to have deactivated.

    Inline table-valued, so it costs an index seek per call; returns exactly one row.
*/
CREATE OR ALTER FUNCTION dbo.fnOrderApprovalContactInactive
(
    @CustomerContactId INT,
    @SentToEmail       NVARCHAR(100)
)
RETURNS TABLE
AS
RETURN
    SELECT CAST(CASE
                    WHEN @CustomerContactId IS NOT NULL THEN
                        CASE WHEN EXISTS (SELECT 1
                                          FROM dbo.CustomerContacts AS cc
                                          WHERE cc.CustomerContactId = @CustomerContactId
                                            AND (cc.IsActive = 0 OR cc.IsDeleted = 1))
                             THEN 1 ELSE 0 END
                    WHEN EXISTS (SELECT 1
                                 FROM dbo.CustomerContacts AS cc
                                 WHERE cc.EmailNormalized = LOWER(LTRIM(RTRIM(@SentToEmail))))
                     AND NOT EXISTS (SELECT 1
                                     FROM dbo.CustomerContacts AS cc
                                     WHERE cc.EmailNormalized = LOWER(LTRIM(RTRIM(@SentToEmail)))
                                       AND cc.IsDeleted = 0
                                       AND cc.IsActive = 1)
                        THEN 1
                    ELSE 0
                END AS BIT) AS IsInactive;
GO
