/*
    Tests for the staff sign-in limit                                                     MBA-1082
    ---------------------------------------------------------------------------------------------
    dbo.CheckStaffSignInThrottle and dbo.RecordStaffSignInResult over dbo.StaffSignInFailures.
    Limits as the app passes them: 5 per e-mail and 10 per IP within 900 seconds.

    Run against a database where the three objects are deployed. Anything other than 'PASS' in
    Result is a failure. Every case runs in a transaction of its own and is rolled back; the
    e-mails and IPs are made up (*.mba1082.test, 192.0.2.x documentation range).
    One batch; the last result set is the report.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(100), Actual NVARCHAR(200),
                    Result NVARCHAR(10));
DECLARE @R TABLE (RetryAfterSeconds INT, LimitedBy NVARCHAR(10));
DECLARE @Wait INT, @By NVARCHAR(10), @N INT, @I INT;
DECLARE @A NVARCHAR(100) = N'a@mba1082.test', @B NVARCHAR(100) = N'b@mba1082.test';
DECLARE @Ip VARCHAR(45) = '192.0.2.10';

/* ---- no failures: allowed ------------------------------------------------------------------- */
BEGIN TRAN;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'no failures', N'0 / NULL', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait = 0 AND @By IS NULL, N'PASS', N'FAIL');
ROLLBACK;

/* ---- 4 failures allowed, the 5th blocks for the whole window -------------------------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 4 BEGIN EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = @Ip, @Succeeded = 0; SET @I += 1; END;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'4 failures on one e-mail', N'0 / NULL', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait = 0, N'PASS', N'FAIL');

    EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = @Ip, @Succeeded = 0;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'5 failures on one e-mail', N'about 900 / email', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait BETWEEN 895 AND 901 AND @By = N'email', N'PASS', N'FAIL');

    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @B, @ClientIp = '192.0.2.99', @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'another e-mail from another IP is not blocked', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');
ROLLBACK;

/* ---- the e-mail key is trimmed and lower-cased ---------------------------------------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 5 BEGIN EXEC dbo.RecordStaffSignInResult @Email = N'  A@MBA1082.Test ', @ClientIp = NULL, @Succeeded = 0; SET @I += 1; END;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'case and spaces count as the same e-mail', N'> 0 / email', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait > 0 AND @By = N'email', N'PASS', N'FAIL');
ROLLBACK;

/* ---- sliding window: waits until the oldest counted failure leaves it ----------------------- */
BEGIN TRAN;
    INSERT dbo.StaffSignInFailures (Email, ClientIp, FailedAt)
    SELECT @A, NULL, DATEADD(SECOND, -840, SYSUTCDATETIME()) FROM (VALUES (1),(2),(3),(4),(5)) AS v(n);
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'5 failures 14 minutes ago', N'about 60', CONCAT(@Wait, N''),
                       IIF(@Wait BETWEEN 55 AND 61, N'PASS', N'FAIL');

    UPDATE dbo.StaffSignInFailures SET FailedAt = DATEADD(SECOND, -901, SYSUTCDATETIME()) WHERE Email = @A;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'failures older than the window do not count', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');
ROLLBACK;

/* ---- IP: 10 failures across different e-mails block that IP, for any e-mail ---------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 10
    BEGIN
        DECLARE @Spray NVARCHAR(100) = CONCAT(N'spray', @I, N'@mba1082.test');
        EXEC dbo.RecordStaffSignInResult @Email = @Spray, @ClientIp = @Ip, @Succeeded = 0;
        SET @I += 1;
    END;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @B, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'10 failures from one IP, other e-mails', N'about 900 / ip', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait BETWEEN 895 AND 901 AND @By = N'ip', N'PASS', N'FAIL');

    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @B, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'no IP given: the IP limit is not checked', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');

    /* Signing in to one account does not reset the IP for guessing the others. */
    EXEC dbo.RecordStaffSignInResult @Email = @B, @ClientIp = @Ip, @Succeeded = 1;
    INSERT @R EXEC dbo.CheckStaffSignInThrottle @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'a success on another e-mail keeps the IP blocked', N'> 0 / ip', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait > 0 AND @By = N'ip', N'PASS', N'FAIL');
ROLLBACK;

/* ---- a success clears that e-mail's failures, and only those --------------------------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 5 BEGIN EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = NULL, @Succeeded = 0; SET @I += 1; END;
    EXEC dbo.RecordStaffSignInResult @Email = @B, @ClientIp = NULL, @Succeeded = 0;
    EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = NULL, @Succeeded = 1;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'success deletes the e-mail''s rows', N'0', CONCAT(@N, N''), IIF(@N = 0, N'PASS', N'FAIL');
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @B;
    INSERT @Out SELECT N'success keeps other e-mails'' rows', N'1', CONCAT(@N, N''), IIF(@N = 1, N'PASS', N'FAIL');
ROLLBACK;

/* ---- rows older than a day are pruned ------------------------------------------------------- */
BEGIN TRAN;
    INSERT dbo.StaffSignInFailures (Email, ClientIp, FailedAt) VALUES (@A, NULL, DATEADD(HOUR, -25, SYSUTCDATETIME()));
    EXEC dbo.RecordStaffSignInResult @Email = @B, @ClientIp = NULL, @Succeeded = 0;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'a row older than a day is pruned', N'0', CONCAT(@N, N''), IIF(@N = 0, N'PASS', N'FAIL');
ROLLBACK;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
