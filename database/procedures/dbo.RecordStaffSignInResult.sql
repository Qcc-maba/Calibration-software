/*
    dbo.RecordStaffSignInResult                                                           MBA-1082
    ---------------------------------------------------------------------------------------------
    Written by the internal app's users.signIn, on its public host only, after the password was
    checked. A failure adds a row to dbo.StaffSignInFailures; a success deletes that e-mail's
    rows, so a user who mistypes and then gets it right starts again from zero.

    A success clears only the e-mail's own rows. Failures against other e-mails from the same IP
    stay, so signing in to one known account does not reset the IP limit for guessing others.

    Every call also prunes rows older than a day (at most 1000 a call), which is far beyond any
    window dbo.CheckStaffSignInThrottle reads.

    There is no @Apply dry run here on purpose: this is the app's own write path, like a session
    table, not a correction someone runs by hand.
*/
CREATE OR ALTER PROCEDURE dbo.RecordStaffSignInResult
    @Email      NVARCHAR(100),
    @ClientIp   VARCHAR(45) = NULL,
    @Succeeded  BIT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @EmailKey NVARCHAR(100) = LOWER(LTRIM(RTRIM(ISNULL(@Email, N''))));

    IF @Succeeded = 1
        DELETE FROM dbo.StaffSignInFailures WHERE Email = @EmailKey;
    ELSE
        INSERT dbo.StaffSignInFailures (Email, ClientIp) VALUES (@EmailKey, @ClientIp);

    DELETE TOP (1000) FROM dbo.StaffSignInFailures
    WHERE FailedAt < DATEADD(DAY, -1, SYSUTCDATETIME());
END
GO
