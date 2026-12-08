/*
    dbo.ReserveStaffSignInAttempt                                                         MBA-1082
    ---------------------------------------------------------------------------------------------
    Called by the internal app's users.signIn, on its public host only, BEFORE the password is
    checked. Either refuses the attempt (RetryAfterSeconds > 0) or counts it and lets it through
    (RetryAfterSeconds = 0). dbo.RecordStaffSignInResult then deletes the e-mail's rows when the
    password was right; a wrong password leaves the counted row as the failure.

    Why: users.signIn had no rate limit and passwords are plaintext (SEC-4). The limits are passed
    in by the app, so there is one place that states them (src/server/auth/sign-in-throttle.ts);
    today 5 attempts per e-mail and 10 per IP within 15 minutes.

    WHY THE CHECK ALSO WRITES (PR #107 / app #254 review): a check that only read, followed by a
    failure written after the password test, let a burst of parallel requests through. 50 calls
    at once from several Vercel instances all saw 4 failures and all reached the password check.
    Here the count and the new row are one step under exclusive application locks on the e-mail
    and on the IP (always taken in that order), so the sixth parallel attempt waits for the fifth
    and then sees it.

    A refused attempt is not counted, so waiting it out always works. The window slides: the
    caller is blocked while @Max... rows fall inside the last @WindowSeconds, and may try again
    when the oldest of those leaves it.

    Accepted risk: anyone who knows a staff e-mail can keep that e-mail blocked on cal.qcc.co.il
    with 5 wrong passwords every 15 minutes, from any address. Stations never call this, so a
    calibrator is never locked out of their own station.

    Returns one row:
        RetryAfterSeconds INT           0 = allowed and counted
        LimitedBy         NVARCHAR(10)  'email', 'ip', 'busy' (no lock within @LockTimeoutMs) or NULL
*/
CREATE OR ALTER PROCEDURE dbo.ReserveStaffSignInAttempt
    @Email              NVARCHAR(100),
    @ClientIp           VARCHAR(45) = NULL,
    @MaxEmailFailures   INT = 5,
    @MaxIpFailures      INT = 10,
    @WindowSeconds      INT = 900,
    /* How long to queue behind a parallel attempt on the same e-mail or IP. The lock is held for about
       a millisecond; a parameter so the test can make the wait run out. */
    @LockTimeoutMs      INT = 10000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* A bad limit is a configuration error, not "no limit": OFFSET would fail with Msg 10742. */
    IF @MaxEmailFailures IS NULL OR @MaxEmailFailures < 1
       OR @MaxIpFailures IS NULL OR @MaxIpFailures < 1
       OR @WindowSeconds IS NULL OR @WindowSeconds < 1
        THROW 51082, 'ReserveStaffSignInAttempt: every limit must be 1 or more.', 1;

    DECLARE @EmailKey  NVARCHAR(100) = LOWER(LTRIM(RTRIM(ISNULL(@Email, N''))));
    DECLARE @EmailLock NVARCHAR(255) = CONCAT(N'StaffSignIn:email:', @EmailKey);
    DECLARE @IpLock    NVARCHAR(255) = CONCAT(N'StaffSignIn:ip:', @ClientIp);
    DECLARE @Lock INT;

    BEGIN TRANSACTION;

    EXEC @Lock = sys.sp_getapplock @Resource = @EmailLock, @LockMode = 'Exclusive',
                                   @LockOwner = 'Transaction', @LockTimeout = @LockTimeoutMs;

    IF @Lock >= 0 AND @ClientIp IS NOT NULL
        EXEC @Lock = sys.sp_getapplock @Resource = @IpLock, @LockMode = 'Exclusive',
                                       @LockOwner = 'Transaction', @LockTimeout = @LockTimeoutMs;

    /* No lock within the timeout: refuse for a minute rather than throw (PR #107 review). The app lets an
       attempt through when this procedure errors, so a throw here would let the very burst that queued
       on the lock reach the password check unlimited. Nothing was written yet, so COMMIT only ends the
       transaction and releases a lock already held; a ROLLBACK would also undo a caller's transaction. */
    IF @Lock < 0
    BEGIN
        COMMIT TRANSACTION;
        SELECT RetryAfterSeconds = 60, LimitedBy = N'busy';
        RETURN;
    END

    DECLARE @Now   DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @Since DATETIME2(3) = DATEADD(SECOND, -@WindowSeconds, @Now);

    /* The @Max-th most recent attempt inside the window. While it exists the caller is blocked;
       it leaves the window @WindowSeconds after it happened. */
    DECLARE @EmailNth DATETIME2(3), @IpNth DATETIME2(3);

    SELECT @EmailNth = FailedAt
    FROM dbo.StaffSignInFailures
    WHERE Email = @EmailKey AND FailedAt > @Since
    ORDER BY FailedAt DESC
    OFFSET (@MaxEmailFailures - 1) ROWS FETCH NEXT 1 ROWS ONLY;

    IF @ClientIp IS NOT NULL
        SELECT @IpNth = FailedAt
        FROM dbo.StaffSignInFailures
        WHERE ClientIp = @ClientIp AND FailedAt > @Since
        ORDER BY FailedAt DESC
        OFFSET (@MaxIpFailures - 1) ROWS FETCH NEXT 1 ROWS ONLY;

    DECLARE @EmailWait INT = IIF(@EmailNth IS NULL, 0,
                                 DATEDIFF(SECOND, @Now, DATEADD(SECOND, @WindowSeconds, @EmailNth)) + 1);
    DECLARE @IpWait    INT = IIF(@IpNth IS NULL, 0,
                                 DATEDIFF(SECOND, @Now, DATEADD(SECOND, @WindowSeconds, @IpNth)) + 1);

    IF @EmailWait = 0 AND @IpWait = 0
        INSERT dbo.StaffSignInFailures (Email, ClientIp, FailedAt) VALUES (@EmailKey, @ClientIp, @Now);

    COMMIT TRANSACTION;

    SELECT RetryAfterSeconds = IIF(@EmailWait >= @IpWait, @EmailWait, @IpWait),
           LimitedBy         = CASE WHEN @EmailWait = 0 AND @IpWait = 0 THEN NULL
                                    WHEN @EmailWait >= @IpWait THEN N'email'
                                    ELSE N'ip' END;
END
GO

/* The read-only check this replaced was never deployed to STAGE or PROD; drop any draft copy. */
IF OBJECT_ID('dbo.CheckStaffSignInThrottle', 'P') IS NOT NULL
    DROP PROCEDURE dbo.CheckStaffSignInThrottle;
GO
