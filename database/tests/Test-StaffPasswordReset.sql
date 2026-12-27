/*
    Tests for the staff password reset                                                    MBA-1130
    ---------------------------------------------------------------------------------------------
    dbo.CreateStaffPasswordReset and dbo.ResetStaffPasswordWithToken over dbo.StaffPasswordResets.
    Limits as the app passes them: 3 per e-mail and 10 per IP within 3600 seconds, links valid 30
    minutes.

    Run against a database where the three objects are deployed. Anything other than 'PASS' in
    Result is a failure. Every case runs in a transaction of its own and is rolled back; the users,
    e-mails and IPs are made up (*.mba1130.test, 192.0.2.x documentation range).
    One batch; the last result set is the report.

    Not covered here, because it needs two sessions (run by hand when the procedure changes):
      - the same token submitted twice at once: exactly one call answers 'Reset'.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(100), Actual NVARCHAR(200),
                    Result NVARCHAR(10));
DECLARE @C TABLE (Outcome NVARCHAR(10), UserId INT, Email NVARCHAR(100), FirstName NVARCHAR(100),
                  LastName NVARCHAR(100), UserRoleId INT, ExpiresAt DATETIME2(3));
DECLARE @R TABLE (Outcome NVARCHAR(10), Email NVARCHAR(100));
DECLARE @Outcome NVARCHAR(10), @UserId INT, @N INT, @I INT, @Err INT, @Pw NVARCHAR(50), @Exp DATETIME2(3);
DECLARE @A NVARCHAR(100) = N'a@mba1130.test', @Ip VARCHAR(45) = '192.0.2.30';
DECLARE @T1 BINARY(32) = HASHBYTES('SHA2_256', N'mba1130-token-1');
DECLARE @T2 BINARY(32) = HASHBYTES('SHA2_256', N'mba1130-token-2');
DECLARE @Ta BINARY(32) = HASHBYTES('SHA2_256', N'mba1130-token-a');
DECLARE @NewUser INT;

/* ---- an unknown e-mail: no user, but the request is recorded (it counts toward the limits) ---- */
BEGIN TRAN;
    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = N'nobody@mba1130.test', @ClientIp = @Ip, @TokenHash = @T1;
    SELECT @Outcome = Outcome, @UserId = UserId FROM @C; DELETE @C;
    SELECT @N = COUNT(*) FROM dbo.StaffPasswordResets WHERE Email = N'nobody@mba1130.test' AND UserId IS NULL AND TokenHash IS NULL;
    INSERT @Out SELECT N'unknown e-mail', N'NoAccount, no user, 1 row', CONCAT(@Outcome, N', ', ISNULL(CONVERT(NVARCHAR(10), @UserId), N'no user'), N', ', @N, N' row'),
                       IIF(@Outcome = N'NoAccount' AND @UserId IS NULL AND @N = 1, N'PASS', N'FAIL');
ROLLBACK;

/* ---- an active user gets a live token; a second request revokes the first ------------------ */
BEGIN TRAN;
    INSERT dbo.Users (FirstName, LastName, Email, [Password], IsActive, CreatedDate, CanApproveReports)
    VALUES (N'Test', N'MBA1130', @A, N'Old-pass1', 1, GETDATE(), 0);
    SET @NewUser = SCOPE_IDENTITY();

    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = N'  A@MBA1130.Test ', @ClientIp = @Ip, @TokenHash = @T1;
    SELECT @Outcome = Outcome, @UserId = UserId, @Exp = ExpiresAt FROM @C; DELETE @C;
    INSERT @Out SELECT N'active user (case and spaces ignored)', N'Issued, the user, ~30 min',
                       CONCAT(@Outcome, N', ', IIF(@UserId = @NewUser, N'the user', N'another'), N', ', DATEDIFF(MINUTE, SYSUTCDATETIME(), @Exp), N' min'),
                       IIF(@Outcome = N'Issued' AND @UserId = @NewUser AND DATEDIFF(SECOND, SYSUTCDATETIME(), @Exp) BETWEEN 1790 AND 1801, N'PASS', N'FAIL');

    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = @Ip, @TokenHash = @T2;
    DELETE @C;
    SELECT @N = COUNT(*) FROM dbo.StaffPasswordResets WHERE UserId = @NewUser AND UsedAt IS NULL AND RevokedAt IS NULL;
    INSERT @Out SELECT N'a second request leaves one live link', N'1', CONCAT(@N, N''), IIF(@N = 1, N'PASS', N'FAIL');

    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T1, @NewPassword = N'New-pass1';
    SELECT @Outcome = Outcome FROM @R; DELETE @R;
    INSERT @Out SELECT N'the revoked first link', N'Invalid', @Outcome, IIF(@Outcome = N'Invalid', N'PASS', N'FAIL');

    /* Counted sign-in failures for the user go away with a successful reset. */
    INSERT dbo.StaffSignInFailures (Email, ClientIp) VALUES (@A, @Ip);

    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T2, @NewPassword = N'New-pass2';
    SELECT @Outcome = Outcome FROM @R; DELETE @R;
    SELECT @Pw = [Password] FROM dbo.Users WHERE ID = @NewUser;
    SELECT @N = COUNT(*) FROM dbo.StaffSignInFailures WHERE Email = @A;
    INSERT @Out SELECT N'the live link resets', N'Reset, new password, 0 failures', CONCAT(@Outcome, N', ', IIF(@Pw = N'New-pass2', N'new password', N'old password'), N', ', @N, N' failures'),
                       IIF(@Outcome = N'Reset' AND @Pw = N'New-pass2' AND @N = 0, N'PASS', N'FAIL');

    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T2, @NewPassword = N'New-pass3';
    SELECT @Outcome = Outcome FROM @R; DELETE @R;
    SELECT @Pw = [Password] FROM dbo.Users WHERE ID = @NewUser;
    INSERT @Out SELECT N'the same link a second time', N'Invalid, password kept', CONCAT(@Outcome, N', ', IIF(@Pw = N'New-pass2', N'kept', N'changed')),
                       IIF(@Outcome = N'Invalid' AND @Pw = N'New-pass2', N'PASS', N'FAIL');
ROLLBACK;

/* ---- an expired link, and a user switched off after the link was sent ---------------------- */
BEGIN TRAN;
    INSERT dbo.Users (FirstName, LastName, Email, [Password], IsActive, CreatedDate, CanApproveReports)
    VALUES (N'Test', N'MBA1130', @A, N'Old-pass1', 1, GETDATE(), 0);
    SET @NewUser = SCOPE_IDENTITY();

    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @T1;
    DELETE @C;
    UPDATE dbo.StaffPasswordResets SET ExpiresAt = DATEADD(SECOND, -1, SYSUTCDATETIME()) WHERE TokenHash = @T1;
    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T1, @NewPassword = N'New-pass1';
    SELECT @Outcome = Outcome FROM @R; DELETE @R;
    INSERT @Out SELECT N'an expired link', N'Invalid', @Outcome, IIF(@Outcome = N'Invalid', N'PASS', N'FAIL');

    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @T2;
    DELETE @C;
    UPDATE dbo.Users SET IsActive = 0 WHERE ID = @NewUser;
    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T2, @NewPassword = N'New-pass2';
    SELECT @Outcome = Outcome FROM @R; DELETE @R;
    SELECT @Pw = [Password] FROM dbo.Users WHERE ID = @NewUser;
    INSERT @Out SELECT N'user switched off after the mail', N'Inactive, password kept', CONCAT(@Outcome, N', ', IIF(@Pw = N'Old-pass1', N'kept', N'changed')),
                       IIF(@Outcome = N'Inactive' AND @Pw = N'Old-pass1', N'PASS', N'FAIL');

    /* Already inactive when asking: no link at all. */
    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @Ta;
    SELECT @Outcome = Outcome FROM @C; DELETE @C;
    INSERT @Out SELECT N'an inactive user asks', N'NoAccount', @Outcome, IIF(@Outcome = N'NoAccount', N'PASS', N'FAIL');
ROLLBACK;

/* ---- limits: 3 per e-mail, 10 per IP; a refused request is not counted --------------------- */
BEGIN TRAN;
    SET @I = 0;
    WHILE @I < 3
    BEGIN
        INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @Ta;
        SET @I += 1;
    END;
    DELETE @C;
    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @Ta;
    SELECT @Outcome = Outcome FROM @C; DELETE @C;
    SELECT @N = COUNT(*) FROM dbo.StaffPasswordResets WHERE Email = @A;
    INSERT @Out SELECT N'the 4th request for one e-mail', N'Limited, 3 rows', CONCAT(@Outcome, N', ', @N, N' rows'),
                       IIF(@Outcome = N'Limited' AND @N = 3, N'PASS', N'FAIL');

    SET @I = 0;
    WHILE @I < 10
    BEGIN
        DECLARE @E NVARCHAR(100) = CONCAT(N'spray', @I, N'@mba1130.test');
        INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @E, @ClientIp = '192.0.2.31', @TokenHash = @Ta;
        SET @I += 1;
    END;
    SELECT @N = COUNT(*) FROM @C WHERE Outcome = N'NoAccount'; DELETE @C;
    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = N'spray-last@mba1130.test', @ClientIp = '192.0.2.31', @TokenHash = @Ta;
    SELECT @Outcome = Outcome FROM @C; DELETE @C;
    INSERT @Out SELECT N'the 11th request from one IP', N'10 let through, then Limited', CONCAT(@N, N' let through, then ', @Outcome),
                       IIF(@N = 10 AND @Outcome = N'Limited', N'PASS', N'FAIL');
ROLLBACK;

/* ---- refusals: a password the column cannot hold, a bad limit ------------------------------ */
SET @Err = NULL;
DECLARE @TooLong NVARCHAR(100) = CONCAT(N'Aa1', REPLICATE(N'a', 48));
BEGIN TRY
    INSERT @R EXEC dbo.ResetStaffPasswordWithToken @TokenHash = @T1, @NewPassword = @TooLong;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
DELETE @R;
INSERT @Out SELECT N'a 51-character password', N'error 51133', CONCAT(N'error ', ISNULL(CONVERT(NVARCHAR(10), @Err), N'none')),
                   IIF(@Err = 51133, N'PASS', N'FAIL');

SET @Err = NULL;
BEGIN TRY
    INSERT @C EXEC dbo.CreateStaffPasswordReset @Email = @A, @ClientIp = NULL, @TokenHash = @Ta, @MaxPerEmail = 0;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
DELETE @C;
INSERT @Out SELECT N'a limit of 0 is refused', N'error 51130', CONCAT(N'error ', ISNULL(CONVERT(NVARCHAR(10), @Err), N'none')),
                   IIF(@Err = 51130, N'PASS', N'FAIL');

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
