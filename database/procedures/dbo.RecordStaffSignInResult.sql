/*
    dbo.RecordStaffSignInResult                                                           MBA-1082
    ---------------------------------------------------------------------------------------------
    Written by the internal app's users.signIn, on its public host only, after the password was
    checked. dbo.ReserveStaffSignInAttempt has already counted the attempt, so:
      - a success deletes that e-mail's rows, so a user who mistypes and then gets it right starts
        again from zero;
      - a failure leaves the counted row as it is.

    A success clears only the e-mail's own rows. Failures against other e-mails from the same IP
    stay, so signing in to one known account does not reset the IP limit for guessing others.

    Every call also prunes up to 1000 rows older than a day, oldest first. It prunes by the
    clustered key (FailureId rises with FailedAt) rather than by FailedAt, which no index leads
    with, so a table swollen by an attack is not scanned on every sign-in (PR #107 review).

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

    /* The first row still inside the day; everything before it in FailureId order is older. */
    DECLARE @KeepFrom BIGINT =
        (SELECT TOP (1) FailureId FROM dbo.StaffSignInFailures
         WHERE FailedAt >= DATEADD(DAY, -1, SYSUTCDATETIME())
         ORDER BY FailureId);

    DELETE FROM dbo.StaffSignInFailures
    WHERE FailureId IN (SELECT TOP (1000) FailureId FROM dbo.StaffSignInFailures
                        WHERE FailureId < ISNULL(@KeepFrom, 9223372036854775807)
                        ORDER BY FailureId);
END
GO
