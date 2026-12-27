/*
    dbo.CreateStaffPasswordReset                                                          MBA-1130
    ---------------------------------------------------------------------------------------------
    Called by the internal app's users.requestPasswordReset (the "forgot password" page) with the
    e-mail the user typed and the SHA-256 of a fresh random token. When the e-mail belongs to
    exactly one user, and that user is active, stores the digest as that user's only live reset token and returns the
    user, so the app can mail the link. Otherwise it records the request and returns no user.

    The app answers the page the same way whatever this returns, so the page cannot be used to find
    which e-mails are staff accounts (the same rule users.signIn follows since MBA-1082).

    Limits, passed in by the app (src/server/auth/password-reset.ts states them): by default 3
    requests per e-mail and 10 per IP within an hour. They stop the page being used to flood a
    mailbox, and to spray the form with guessed e-mails. Every request that is let through is
    counted, for unknown e-mails too, so the limit itself does not tell real accounts apart. A
    refused request is not counted, so waiting it out always works. The count and the insert are
    one step under exclusive application locks on the e-mail and on the IP (in that order), as in
    dbo.ReserveStaffSignInAttempt, so a burst of parallel requests cannot all pass the check.

    Not here on purpose: the role check. Customers (role "customer") and external validators use
    the customer portal and are refused a staff session (MBA-1080); role names live in the app, so
    the app checks the returned UserRoleId and sends no mail to them. Their token stays unmailed and
    expires unused.

    No @Apply dry run: this is the app's own write path, like dbo.ReserveStaffSignInAttempt.

    Returns one row:
        Outcome     NVARCHAR(10)  'Issued'    the token is live; mail it
                                  'NoAccount' no user has this e-mail, more than one does (active
                                              or not), or the one who does is switched off
                                  'Limited'   too many requests (or no lock within @LockTimeoutMs);
                                              nothing was written
        UserId, Email, FirstName, LastName, UserRoleId, ExpiresAt   only when 'Issued'
*/
CREATE OR ALTER PROCEDURE dbo.CreateStaffPasswordReset
    @Email          NVARCHAR(100),
    @ClientIp       VARCHAR(45) = NULL,
    @TokenHash      BINARY(32),
    @ValidMinutes   INT = 30,
    @MaxPerEmail    INT = 3,
    @MaxPerIp       INT = 10,
    @WindowSeconds  INT = 3600,
    @LockTimeoutMs  INT = 10000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* A bad limit is a configuration error, not "no limit". */
    IF @MaxPerEmail IS NULL OR @MaxPerEmail < 1
       OR @MaxPerIp IS NULL OR @MaxPerIp < 1
       OR @WindowSeconds IS NULL OR @WindowSeconds < 1
       OR @ValidMinutes IS NULL OR @ValidMinutes < 1 OR @ValidMinutes > 1440
        THROW 51130, 'CreateStaffPasswordReset: every limit must be 1 or more, and @ValidMinutes at most 1440.', 1;

    /* An all-zero digest is what an app bug (an empty buffer) would send; refuse it rather than
       store a token every such bug would match. */
    IF @TokenHash IS NULL OR @TokenHash = 0x0000000000000000000000000000000000000000000000000000000000000000
        THROW 51131, 'CreateStaffPasswordReset: @TokenHash is required.', 1;

    DECLARE @EmailKey  NVARCHAR(100) = LOWER(LTRIM(RTRIM(ISNULL(@Email, N''))));
    DECLARE @EmailLock NVARCHAR(255) = CONCAT(N'StaffPasswordReset:email:', @EmailKey);
    DECLARE @IpLock    NVARCHAR(255) = CONCAT(N'StaffPasswordReset:ip:', @ClientIp);
    DECLARE @Lock INT;

    BEGIN TRANSACTION;

    EXEC @Lock = sys.sp_getapplock @Resource = @EmailLock, @LockMode = 'Exclusive',
                                   @LockOwner = 'Transaction', @LockTimeout = @LockTimeoutMs;

    IF @Lock >= 0 AND @ClientIp IS NOT NULL
        EXEC @Lock = sys.sp_getapplock @Resource = @IpLock, @LockMode = 'Exclusive',
                                       @LockOwner = 'Transaction', @LockTimeout = @LockTimeoutMs;

    /* No lock in time: refuse, nothing written (COMMIT only releases what was taken). */
    IF @Lock < 0
    BEGIN
        COMMIT TRANSACTION;
        SELECT Outcome = N'Limited', UserId = CAST(NULL AS INT), Email = CAST(NULL AS NVARCHAR(100)),
               FirstName = CAST(NULL AS NVARCHAR(100)), LastName = CAST(NULL AS NVARCHAR(100)),
               UserRoleId = CAST(NULL AS INT), ExpiresAt = CAST(NULL AS DATETIME2(3));
        RETURN;
    END

    DECLARE @Now   DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Since DATETIME2(3) = DATEADD(SECOND, -@WindowSeconds, @Now);

    DECLARE @ByEmail INT = (SELECT COUNT(*) FROM dbo.StaffPasswordResets
                            WHERE Email = @EmailKey AND RequestedAt > @Since);
    DECLARE @ByIp    INT = IIF(@ClientIp IS NULL, 0,
                               (SELECT COUNT(*) FROM dbo.StaffPasswordResets
                                WHERE ClientIp = @ClientIp AND RequestedAt > @Since));

    IF @ByEmail >= @MaxPerEmail OR @ByIp >= @MaxPerIp
    BEGIN
        COMMIT TRANSACTION;
        SELECT Outcome = N'Limited', UserId = CAST(NULL AS INT), Email = CAST(NULL AS NVARCHAR(100)),
               FirstName = CAST(NULL AS NVARCHAR(100)), LastName = CAST(NULL AS NVARCHAR(100)),
               UserRoleId = CAST(NULL AS INT), ExpiresAt = CAST(NULL AS DATETIME2(3));
        RETURN;
    END

    /* Exactly one user with this e-mail, and that user active. dbo.Users.Email has no unique
       constraint, and GetLoginUser looks the e-mail up with no IsActive filter, so with any duplicate,
       active or switched off, it may compare against the other row's password: a reset there would
       answer "password changed" and still not let the user in. A duplicated e-mail therefore gets no
       link at all (PR #171 review; 0 duplicates on the local STAGE copy 2026-12-27, and the recorded
       PROD ones are all customers, who get no link anyway). */
    DECLARE @Matches INT, @UserId INT, @IsActive BIT;

    SELECT @Matches = COUNT(*), @UserId = MAX(ID), @IsActive = CAST(MAX(CAST(IsActive AS TINYINT)) AS BIT)
    FROM dbo.Users
    WHERE Email = @EmailKey;

    IF @Matches <> 1 OR @IsActive = 0
        SET @UserId = NULL;

    DECLARE @ExpiresAt DATETIME2(3) = IIF(@UserId IS NULL, NULL, DATEADD(MINUTE, @ValidMinutes, @Now));

    /* At most one live link per user: an earlier one stops working when a new one is sent. */
    IF @UserId IS NOT NULL
        UPDATE dbo.StaffPasswordResets
        SET RevokedAt = @Now
        WHERE UserId = @UserId AND UsedAt IS NULL AND RevokedAt IS NULL;

    INSERT dbo.StaffPasswordResets (Email, ClientIp, UserId, TokenHash, RequestedAt, ExpiresAt)
    VALUES (@EmailKey, @ClientIp, @UserId, IIF(@UserId IS NULL, NULL, @TokenHash), @Now, @ExpiresAt);

    COMMIT TRANSACTION;

    /* Prune up to 1000 rows older than 7 days by the clustered key (RequestId rises with RequestedAt),
       so a table swollen by a flood is not scanned on every request. The request is already committed,
       so a failed prune (deadlock, lock timeout) must not turn it into an error with no mail: it is
       ignored, and the next request prunes again (PR #171 review). */
    BEGIN TRY
        DECLARE @KeepFrom BIGINT =
            (SELECT TOP (1) RequestId FROM dbo.StaffPasswordResets
             WHERE RequestedAt >= DATEADD(DAY, -7, @Now)
             ORDER BY RequestId);

        DELETE FROM dbo.StaffPasswordResets
        WHERE RequestId IN (SELECT TOP (1000) RequestId FROM dbo.StaffPasswordResets
                            WHERE RequestId < ISNULL(@KeepFrom, 9223372036854775807)
                            ORDER BY RequestId);
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    END CATCH;

    IF @UserId IS NULL
        SELECT Outcome = N'NoAccount', UserId = CAST(NULL AS INT), Email = CAST(NULL AS NVARCHAR(100)),
               FirstName = CAST(NULL AS NVARCHAR(100)), LastName = CAST(NULL AS NVARCHAR(100)),
               UserRoleId = CAST(NULL AS INT), ExpiresAt = CAST(NULL AS DATETIME2(3));
    ELSE
        SELECT Outcome = N'Issued', UserId = u.ID, Email = u.Email, FirstName = u.FirstName,
               LastName = u.LastName, UserRoleId = u.UserRoleId, ExpiresAt = @ExpiresAt
        FROM dbo.Users u
        WHERE u.ID = @UserId;
END
GO
