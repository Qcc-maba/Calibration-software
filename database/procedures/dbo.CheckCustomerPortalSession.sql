SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.CheckCustomerPortalSession                                                     MBA-1085
    ---------------------------------------------------------------------------------------------
    Is this portal session still allowed? Called by the web app on EVERY customer-portal request
    (the tRPC customer procedures, the root layout, the invoice-document route), after it has
    verified the cookie's signature and expiry itself.

    WHY
    ---
    The session is a signed cookie valid for 12 hours, and until now nothing but its signature was
    checked. A contact deactivated in Priority kept an open session for the rest of that time,
    seeing empty screens (the data procedures already skip inactive contacts) but still signed in.
    The ticket asks for the session to end and every request to be refused.

    THE RULE
    --------
    'Inactive' when any of these holds; 'Active' otherwise.
      NoActiveContact  the e-mail has no active, undeleted CustomerContacts row now.
      Revoked          dbo.CustomerPortalRevocation has a row for the e-mail at or after the
                       session's issue time: access was lost after the session began. This holds
                       even if the contact has since been reactivated - a returning contact signs
                       in again (decision on MBA-1085).
      NoIssueTime      @IssuedAt is NULL: a cookie minted before MBA-1085 carried no issue time,
                       so it cannot be compared with a revocation. Refused once; the visitor signs
                       in again and gets a cookie that has one.
    A contact still active on another customer keeps the session (decision on MBA-1085); what it
    may see is narrowed by dbo.GetPortalCustomerIds, as on every screen.

    COST
    ----
    Two index seeks: IX_CustomerContacts_EmailNormalized and
    IX_CustomerPortalRevocation_Email_RevokedAt. @IncludeCustomer = 1 also resolves the caller's
    primary customer through dbo.GetPortalCustomerIds, which counts devices and is as heavy as any
    data screen; the layout asks for it once per page load, the per-request check does not.

    Parameters
      @Email           the session's e-mail (normalised here)
      @IssuedAtUnix    the cookie's iat as is: seconds since 1970-01-01 UTC; NULL for an old cookie.
                       BIGINT, not DATETIME2: Prisma sends a JavaScript null as an INT parameter,
                       and SQL Server refuses INT for a DATETIME2 parameter even when it is NULL
                       ("Operand type clash") - found in the MBA-1085 local end-to-end test.
      @IncludeCustomer 1 = also return the current primary customer, for the portal header

    Returns exactly 1 row:
      Status 'Active' | 'Inactive', Reason (NULL when Active), CustomerId, CustomerName
      (the last two only with @IncludeCustomer = 1 and Status 'Active').

    Read-only.
*/
CREATE OR ALTER PROCEDURE dbo.CheckCustomerPortalSession
    @Email           NVARCHAR(100),
    @IssuedAtUnix    BIGINT = NULL,
    @IncludeCustomer BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @NormalizedEmail NVARCHAR(100) = LOWER(LTRIM(RTRIM(@Email)));
    DECLARE @IssuedAt DATETIME2(3) =
        CASE WHEN @IssuedAtUnix IS NULL THEN NULL
             ELSE DATEADD(SECOND, @IssuedAtUnix % 86400,
                          DATEADD(DAY, @IssuedAtUnix / 86400, CAST('1970-01-01' AS DATETIME2(3))))
        END;   /* DATEADD takes an INT, so days and seconds are added separately */
    DECLARE @Reason NVARCHAR(20) = NULL;

    IF NULLIF(@NormalizedEmail, N'') IS NULL
        OR NOT EXISTS (SELECT 1
                       FROM dbo.CustomerContacts AS cc
                       WHERE cc.EmailNormalized = @NormalizedEmail
                         AND cc.IsDeleted = 0
                         AND cc.IsActive = 1)
        SET @Reason = N'NoActiveContact';
    ELSE IF @IssuedAt IS NULL
        SET @Reason = N'NoIssueTime';
    ELSE IF EXISTS (SELECT 1
                    FROM dbo.CustomerPortalRevocation AS r
                    WHERE r.Email = @NormalizedEmail
                      AND r.RevokedAt >= @IssuedAt)
        SET @Reason = N'Revoked';

    DECLARE @CustomerId INT = NULL, @CustomerName NVARCHAR(200) = NULL;

    IF @Reason IS NULL AND @IncludeCustomer = 1
        SELECT @CustomerId = p.CustomerId, @CustomerName = p.CustomerName
        FROM dbo.GetPortalCustomerIds(@NormalizedEmail) AS p
        WHERE p.IsPrimary = 1;

    SELECT CAST(CASE WHEN @Reason IS NULL THEN N'Active' ELSE N'Inactive' END AS NVARCHAR(10)) AS Status,
           @Reason       AS Reason,
           @CustomerId   AS CustomerId,
           @CustomerName AS CustomerName;
END
GO
