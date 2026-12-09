/*
    Tests for the staff sign-in limit                                                     MBA-1082
    ---------------------------------------------------------------------------------------------
    dbo.ReserveStaffSignInAttempt and dbo.RecordStaffSignInResult over dbo.StaffSignInFailures.
    Limits as the app passes them: 5 per e-mail and 10 per IP within 900 seconds.

    Run against a database where the three objects are deployed. Anything other than 'PASS' or
    'SKIP' in Result is a failure. Every case runs in a transaction of its own and is rolled back;
    the e-mails and IPs are made up (*.mba1082.test, 192.0.2.x documentation range).
    One batch; the last result set is the report.

    Not covered here, because they need two sessions (run by hand when the procedure changes):
      - parallel callers: 20 sessions reserving for one e-mail at once must let exactly 5 through;
      - the lock timeout: while another session holds the e-mail's app lock
        (sp_getapplock N'StaffSignIn:email:<e-mail>' inside an open transaction), a call with
        @LockTimeoutMs = 500 must answer RetryAfterSeconds = 60, LimitedBy = 'busy', and add no row.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(100), Actual NVARCHAR(200),
                    Result NVARCHAR(10));
DECLARE @R TABLE (RetryAfterSeconds INT, LimitedBy NVARCHAR(10));
DECLARE @Wait INT, @By NVARCHAR(10), @N INT, @I INT, @Err INT;
DECLARE @A NVARCHAR(100) = N'a@mba1082.test', @B NVARCHAR(100) = N'b@mba1082.test';
DECLARE @Ip VARCHAR(45) = '192.0.2.10';

/* ---- the first attempt is allowed and counted ----------------------------------------------- */
BEGIN TRAN;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'first attempt', N'0 / NULL, 1 row', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL'), N', ', @N, N' row'),
                       IIF(@Wait = 0 AND @By IS NULL AND @N = 1, N'PASS', N'FAIL');
ROLLBACK;

/* ---- five attempts allowed, the sixth refused and not counted ------------------------------ */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 5
    BEGIN
        INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
        SET @I += 1;
    END;
    SELECT @N = COUNT(*) FROM @R WHERE RetryAfterSeconds = 0; DELETE @R;
    INSERT @Out SELECT N'5 attempts on one e-mail', N'5 allowed', CONCAT(@N, N' allowed'), IIF(@N = 5, N'PASS', N'FAIL');

    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'the 6th attempt', N'about 900 / email', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait BETWEEN 895 AND 901 AND @By = N'email', N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'a refused attempt is not counted', N'5 rows', CONCAT(@N, N' rows'), IIF(@N = 5, N'PASS', N'FAIL');

    /* A wrong password after an allowed attempt keeps the row as it is. */
    EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = @Ip, @Succeeded = 0;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'recording a failure adds nothing more', N'5 rows', CONCAT(@N, N' rows'), IIF(@N = 5, N'PASS', N'FAIL');

    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @B, @ClientIp = '192.0.2.99', @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'another e-mail from another IP is not blocked', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');
ROLLBACK;

/* ---- the e-mail key is trimmed and lower-cased ---------------------------------------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 5
    BEGIN
        INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = N'  A@MBA1082.Test ', @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
        SET @I += 1;
    END;
    DELETE @R;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'case and spaces count as the same e-mail', N'> 0 / email', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait > 0 AND @By = N'email', N'PASS', N'FAIL');
ROLLBACK;

/* ---- sliding window: waits until the oldest counted attempt leaves it ----------------------- */
BEGIN TRAN;
    INSERT dbo.StaffSignInFailures (Email, ClientIp, FailedAt)
    SELECT @A, NULL, DATEADD(SECOND, -840, SYSUTCDATETIME()) FROM (VALUES (1),(2),(3),(4),(5)) AS v(n);
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'5 attempts 14 minutes ago', N'about 60', CONCAT(@Wait, N''),
                       IIF(@Wait BETWEEN 55 AND 61, N'PASS', N'FAIL');

    UPDATE dbo.StaffSignInFailures SET FailedAt = DATEADD(SECOND, -901, SYSUTCDATETIME()) WHERE Email = @A;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'attempts older than the window do not count', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');
ROLLBACK;

/* ---- IP: 10 attempts across different e-mails block that IP, for any e-mail ---------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 10
    BEGIN
        DECLARE @Spray NVARCHAR(100) = CONCAT(N'spray', @I, N'@mba1082.test');
        INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @Spray, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
        SET @I += 1;
    END;
    DELETE @R;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @B, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'10 attempts from one IP, other e-mails', N'about 900 / ip', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait BETWEEN 895 AND 901 AND @By = N'ip', N'PASS', N'FAIL');

    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @B, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds FROM @R; DELETE @R;
    INSERT @Out SELECT N'no IP given: the IP limit is not checked', N'0', CONCAT(@Wait, N''),
                       IIF(@Wait = 0, N'PASS', N'FAIL');

    /* Signing in to one account does not reset the IP for guessing the others. */
    EXEC dbo.RecordStaffSignInResult @Email = @B, @ClientIp = @Ip, @Succeeded = 1;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = @Ip, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    SELECT @Wait = RetryAfterSeconds, @By = LimitedBy FROM @R; DELETE @R;
    INSERT @Out SELECT N'a success on another e-mail keeps the IP blocked', N'> 0 / ip', CONCAT(@Wait, N' / ', ISNULL(@By, N'NULL')),
                       IIF(@Wait > 0 AND @By = N'ip', N'PASS', N'FAIL');
ROLLBACK;

/* ---- a success clears that e-mail's rows, and only those ------------------------------------ */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 4
    BEGIN
        INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
        SET @I += 1;
    END;
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @B, @ClientIp = NULL, @MaxEmailFailures = 5, @MaxIpFailures = 10, @WindowSeconds = 900;
    DELETE @R;
    EXEC dbo.RecordStaffSignInResult @Email = @A, @ClientIp = NULL, @Succeeded = 1;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'success deletes the e-mail''s rows', N'0', CONCAT(@N, N''), IIF(@N = 0, N'PASS', N'FAIL');
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @B;
    INSERT @Out SELECT N'success keeps other e-mails'' rows', N'1', CONCAT(@N, N''), IIF(@N = 1, N'PASS', N'FAIL');
ROLLBACK;

/* ---- rows older than a day are pruned, oldest first ----------------------------------------
   The prune goes by FailureId and stops at the first row still inside the day, at most 1000 rows a
   call. A row this test inserts has the newest FailureId, so the prune reaches it only on a quiet
   table: no row from the last day and fewer than 1000 rows. Otherwise the case reports SKIP
   (PR #107 review), e.g. on STAGE right after testing sign-in, or on PROD. */
DECLARE @Busy INT =
    (SELECT COUNT(*) FROM dbo.StaffSignInFailures WHERE FailedAt >= DATEADD(DAY, -1, SYSUTCDATETIME()));
DECLARE @Total INT = (SELECT COUNT(*) FROM dbo.StaffSignInFailures);
IF @Busy = 0 AND @Total < 1000
BEGIN
    BEGIN TRAN;
        INSERT dbo.StaffSignInFailures (Email, ClientIp, FailedAt) VALUES (@A, NULL, DATEADD(YEAR, -10, SYSUTCDATETIME()));
        EXEC dbo.RecordStaffSignInResult @Email = @B, @ClientIp = NULL, @Succeeded = 1;
        SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A AND FailedAt < DATEADD(YEAR, -9, SYSUTCDATETIME());
        INSERT @Out SELECT N'a row older than a day is pruned', N'0', CONCAT(@N, N''), IIF(@N = 0, N'PASS', N'FAIL');
    ROLLBACK;
END
ELSE
    INSERT @Out SELECT N'a row older than a day is pruned', N'a quiet table',
                       CONCAT(@Busy, N' rows from the last day, ', @Total, N' in all'), N'SKIP';

/* ---- a bad limit is refused, not treated as no limit --------------------------------------- */
SET @Err = NULL;
BEGIN TRY
    INSERT @R EXEC dbo.ReserveStaffSignInAttempt @Email = @A, @ClientIp = NULL, @MaxEmailFailures = 0, @MaxIpFailures = 10, @WindowSeconds = 900;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
DELETE @R;
INSERT @Out SELECT N'a limit of 0 is refused', N'error 51082', CONCAT(N'error ', ISNULL(CONVERT(NVARCHAR(10), @Err), N'none')),
                   IIF(@Err = 51082, N'PASS', N'FAIL');

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
