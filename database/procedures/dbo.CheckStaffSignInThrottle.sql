/*
    dbo.CheckStaffSignInThrottle                                                          MBA-1082
    ---------------------------------------------------------------------------------------------
    Asked by the internal app's users.signIn, on its public host only, BEFORE the password is
    checked. Answers how many seconds the caller must wait; 0 means go ahead.

    Why: users.signIn had no rate limit and passwords are plaintext (SEC-4). The limits are passed
    in by the app, so there is one place that states them (src/server/auth/sign-in-throttle.ts);
    today 5 failures per e-mail and 10 per IP within 15 minutes.

    A window is sliding: the caller is blocked while @Max... failures fall inside the last
    @WindowSeconds, and may try again when the oldest of those leaves the window. A blocked attempt
    is not recorded, so waiting it out always works.

    Reads only. dbo.StaffSignInFailures holds the rows; dbo.RecordStaffSignInResult writes them.

    Returns one row:
        RetryAfterSeconds INT           0 = allowed
        LimitedBy         NVARCHAR(10)  'email', 'ip' or NULL
*/
CREATE OR ALTER PROCEDURE dbo.CheckStaffSignInThrottle
    @Email              NVARCHAR(100),
    @ClientIp           VARCHAR(45) = NULL,
    @MaxEmailFailures   INT = 5,
    @MaxIpFailures      INT = 10,
    @WindowSeconds      INT = 900
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Now      DATETIME2(3)  = SYSUTCDATETIME();
    DECLARE @Since    DATETIME2(3)  = DATEADD(SECOND, -@WindowSeconds, @Now);
    DECLARE @EmailKey NVARCHAR(100) = LOWER(LTRIM(RTRIM(ISNULL(@Email, N''))));

    /* The @Max-th most recent failure inside the window. While it exists the caller is blocked;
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

    SELECT RetryAfterSeconds = IIF(@EmailWait >= @IpWait, @EmailWait, @IpWait),
           LimitedBy         = CASE WHEN @EmailWait = 0 AND @IpWait = 0 THEN NULL
                                    WHEN @EmailWait >= @IpWait THEN N'email'
                                    ELSE N'ip' END;
END
GO
