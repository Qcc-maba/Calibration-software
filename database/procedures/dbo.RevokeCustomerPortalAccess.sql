SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.RevokeCustomerPortalAccess                                                     MBA-1085
    ---------------------------------------------------------------------------------------------
    Records that an e-mail has lost its portal access, so that every session issued before now is
    refused (dbo.CheckCustomerPortalSession), even after the contact is reactivated. Also kills any
    login code still open for that e-mail.

    Called by whatever has just turned contact rows inactive or moved an e-mail off a contact row:
    stg.SyncCustomerContactsActiveFromPriority, stg.MergeCustomersContactsData and
    dbo.CreateCustomerPortalOtp. The caller does not have to work out whether the e-mail is now
    without access - it passes every e-mail it touched, and this procedure keeps only those with
    no active, undeleted contact row left. An e-mail still active on another customer keeps its
    access (decision on MBA-1085: a partly deactivated user keeps the customers that are active).

    INTERFACE
      The caller creates and fills  #PortalRevokeCandidates (Email NVARCHAR(100))  before the call.
      A temp table rather than a table type, so no type has to be deployed first and the caller
      can fill it with INSERT ... SELECT from whatever it just changed.
      @Reason   'Sync' | 'SignIn' | 'Merge' - stored on the row, for whoever investigates later.
      @Revoked  OUTPUT: how many e-mails were revoked.

    It returns NO result set on purpose. dbo.CreateCustomerPortalOtp calls it, and that
    procedure's caller reads the first result set as its answer.

    Writes, always: it has no @Apply of its own, because every caller already has one (or, for
    the sign-in path, is acting on what Priority says right now).
*/
CREATE OR ALTER PROCEDURE dbo.RevokeCustomerPortalAccess
    @Reason  NVARCHAR(20),
    @Revoked INT = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    SET @Revoked = 0;

    IF OBJECT_ID('tempdb..#PortalRevokeCandidates') IS NULL
        THROW 51085, 'dbo.RevokeCustomerPortalAccess: the caller must create #PortalRevokeCandidates (Email NVARCHAR(100)).', 1;

    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Lost TABLE (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT PRIMARY KEY);

    /* COLLATE: the caller's temp table takes tempdb's collation (the server's, e.g.
       SQL_Latin1_General_CP1_CI_AS), and comparing it with CustomerContacts.EmailNormalized fails
       outright with a collation conflict. Found in the MBA-1085 local end-to-end test. */
    INSERT INTO @Lost (Email)
    SELECT DISTINCT n.Email
    FROM (
        SELECT LOWER(LTRIM(RTRIM(c.Email))) COLLATE DATABASE_DEFAULT AS Email
        FROM #PortalRevokeCandidates AS c
    ) AS n
    WHERE NULLIF(n.Email, N'') IS NOT NULL
      AND NOT EXISTS (
            SELECT 1
            FROM dbo.CustomerContacts AS cc
            WHERE cc.EmailNormalized = n.Email
              AND cc.IsDeleted = 0
              AND cc.IsActive = 1);

    INSERT INTO dbo.CustomerPortalRevocation (Email, RevokedAt, Reason)
    SELECT l.Email, @Now, @Reason
    FROM @Lost AS l;

    SET @Revoked = @@ROWCOUNT;

    /* A code requested before the deactivation must not be redeemable after it. */
    UPDATE o
    SET o.InvalidatedAt = @Now
    FROM dbo.CustomerPortalOtp AS o
    INNER JOIN @Lost AS l ON l.Email = o.Email
    WHERE o.ConsumedAt IS NULL
      AND o.InvalidatedAt IS NULL;
END
GO
