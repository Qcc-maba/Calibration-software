/*
    dbo.StaffPasswordResets                                                               MBA-1130
    ---------------------------------------------------------------------------------------------
    One row per "forgot password" request on the internal app's sign-in page. Before this table
    there was no way for a staff user to recover a lost password: the sign-in page showed a
    "can't sign in / forgot password" text styled as a link that did nothing, so someone had to
    change the password in the database or in user management.

    dbo.CreateStaffPasswordReset writes a row for EVERY request it lets through, also for an
    e-mail that belongs to no active user (UserId and TokenHash NULL), because the request limits
    count rows per e-mail and per IP: counting only real accounts would let a caller see from the
    limit which e-mails exist. dbo.ResetStaffPasswordWithToken spends a row's token.

    TokenHash is SHA-256 of the 256-bit random token mailed to the user; the token itself is never
    stored, so a copy of this table cannot be used to reset anyone's password. No pepper: the token
    is random, not a password, so there is nothing to brute-force from the digest.

    A row's token is live while UsedAt and RevokedAt are NULL and ExpiresAt is in the future. A new
    request, or a successful reset, revokes the user's other live tokens, so at most one link per
    user works at a time. Rows older than 7 days are pruned by dbo.CreateStaffPasswordReset.

    Email is stored trimmed and lower-cased. ClientIp is the first x-forwarded-for hop on Vercel
    (an IPv6 address cut to its /64), the same key dbo.StaffSignInFailures uses, or NULL.

    Read it with:
        SELECT TOP (50) RequestId, Email, UserId, RequestedAt, ExpiresAt, UsedAt, RevokedAt
        FROM dbo.StaffPasswordResets ORDER BY RequestId DESC;
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.StaffPasswordResets', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.StaffPasswordResets
    (
        RequestId    BIGINT IDENTITY(1,1) NOT NULL,
        Email        NVARCHAR(100) NOT NULL,
        ClientIp     VARCHAR(45)   NULL,
        UserId       INT           NULL,
        TokenHash    BINARY(32)    NULL,
        RequestedAt  DATETIME2(3)  NOT NULL
            CONSTRAINT DF_StaffPasswordResets_RequestedAt DEFAULT (SYSUTCDATETIME()),
        ExpiresAt    DATETIME2(3)  NULL,
        UsedAt       DATETIME2(3)  NULL,
        RevokedAt    DATETIME2(3)  NULL,
        CONSTRAINT PK_StaffPasswordResets PRIMARY KEY CLUSTERED (RequestId),
        CONSTRAINT CK_StaffPasswordResets_Token
            CHECK ((UserId IS NULL AND TokenHash IS NULL AND ExpiresAt IS NULL)
                OR (UserId IS NOT NULL AND TokenHash IS NOT NULL AND ExpiresAt IS NOT NULL))
    );
END
GO

/* Not filtered and not unique on purpose: a filtered index makes every INSERT fail (Msg 1934) in a
   session with QUOTED_IDENTIFIER OFF (sqlcmd's default), and a unique index allows only one NULL.
   Two random 256-bit tokens do not collide. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffPasswordResets_TokenHash'
                 AND object_id = OBJECT_ID('dbo.StaffPasswordResets'))
    CREATE INDEX IX_StaffPasswordResets_TokenHash ON dbo.StaffPasswordResets (TokenHash);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffPasswordResets_Email_RequestedAt'
                 AND object_id = OBJECT_ID('dbo.StaffPasswordResets'))
    CREATE INDEX IX_StaffPasswordResets_Email_RequestedAt ON dbo.StaffPasswordResets (Email, RequestedAt);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffPasswordResets_ClientIp_RequestedAt'
                 AND object_id = OBJECT_ID('dbo.StaffPasswordResets'))
    CREATE INDEX IX_StaffPasswordResets_ClientIp_RequestedAt ON dbo.StaffPasswordResets (ClientIp, RequestedAt);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffPasswordResets_UserId'
                 AND object_id = OBJECT_ID('dbo.StaffPasswordResets'))
    CREATE INDEX IX_StaffPasswordResets_UserId ON dbo.StaffPasswordResets (UserId);
GO
