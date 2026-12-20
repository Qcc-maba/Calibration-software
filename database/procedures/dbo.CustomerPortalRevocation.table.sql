/*
    dbo.CustomerPortalRevocation  --  the moments a portal e-mail lost its access.     MBA-1085

    A portal session is a signed cookie, valid for 12 hours, that no server keeps a list of. A
    contact deactivated in Priority must lose a session issued before the deactivation, and must
    not get it back when reactivated: a returning contact signs in again (decision on MBA-1085).
    "Has no active contact row now" covers the first half only. A contact deactivated at 10:00
    and reactivated at 10:30 has an active row again by 10:31, and a cookie from 09:00 would
    work again. This table is the memory of that 10:00.

    A row is written when an e-mail goes from at least one active CustomerContacts row to none,
    by dbo.RevokeCustomerPortalAccess. dbo.CheckCustomerPortalSession refuses a session issued
    before the latest row for its e-mail. Rows are never updated or deleted.

    Email is stored normalised (lower case, trimmed), as dbo.CustomerPortalOtp stores it.
    All timestamps are UTC.
*/
IF OBJECT_ID('dbo.CustomerPortalRevocation', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CustomerPortalRevocation
    (
        CustomerPortalRevocationId BIGINT        IDENTITY(1, 1) NOT NULL,
        Email                      NVARCHAR(100) NOT NULL,
        RevokedAt                  DATETIME2(3)  NOT NULL
            CONSTRAINT DF_CustomerPortalRevocation_RevokedAt DEFAULT (SYSUTCDATETIME()),
        /* What noticed it: 'Sync' (the 5-minute job), 'SignIn' (a live Priority check when a code
           was requested), 'Merge' (stg.MergeCustomersContactsData). */
        Reason                     NVARCHAR(20)  NOT NULL,
        CONSTRAINT PK_CustomerPortalRevocation PRIMARY KEY CLUSTERED (CustomerPortalRevocationId)
    );

    /* The session check asks for the latest revocation of one e-mail. */
    CREATE NONCLUSTERED INDEX IX_CustomerPortalRevocation_Email_RevokedAt
        ON dbo.CustomerPortalRevocation (Email, RevokedAt DESC);
END
GO
