-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.ResetStaffPasswordWithToken                                                       MBA-1130
    ---------------------------------------------------------------------------------------------
    Called by the internal app's users.resetPassword (the page a reset e-mail links to) with the
    SHA-256 of the token from the link and the new password. Spends the token and sets the
    password in one transaction, so a link works once even when it is submitted twice at the same
    moment: the token row is read under UPDLOCK, and the second caller waits and then sees UsedAt.
    The link only works for the address it was mailed to: once the user's e-mail changes, it is
    refused.

    On success it also:
      - revokes the user's other live reset tokens;
      - clears the user's counted sign-in failures (dbo.StaffSignInFailures, MBA-1082), so the user
        is not still blocked on cal.qcc.co.il by the wrong guesses that made them reset.

    The password is stored as dbo.EditUserRecord stores it: in plaintext. That is SEC-4
    (SECURITY.md), which this ticket neither fixes nor makes worse; when passwords are hashed, this
    procedure changes with EditUserRecord and GetLoginUser.

    The password policy (length, upper/lower case, digit) is checked by the app. This procedure
    checks only what would otherwise go wrong silently: dbo.Users.Password is NVARCHAR(50), so a
    longer value would be cut short and the user could never sign in with what they typed.

    No @Apply dry run: this is the app's own write path.

    Returns one row:
        Outcome  NVARCHAR(10)  'Reset'     the password was changed
                               'Invalid'   no live token has this digest: unknown, already used,
                                           revoked by a newer request, or expired; or the user's
                                           e-mail changed after the link was mailed
                               'Inactive'  the token is live but the user was switched off since
        Email    the user's e-mail, only when 'Reset'
*/
CREATE OR ALTER PROCEDURE dbo.ResetStaffPasswordWithToken
    @TokenHash    BINARY(32),
    @NewPassword  NVARCHAR(100)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @NewPassword IS NULL OR LEN(@NewPassword) = 0
        THROW 51132, 'ResetStaffPasswordWithToken: @NewPassword is required.', 1;

    /* DATALENGTH, not LEN: LEN ignores trailing spaces, which the column would still have to hold. */
    IF DATALENGTH(@NewPassword) / 2 > 50
        THROW 51133, 'ResetStaffPasswordWithToken: @NewPassword is longer than dbo.Users.Password (50 characters).', 1;

    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();
    DECLARE @RequestId BIGINT, @UserId INT, @MailedTo NVARCHAR(100), @ExpiresAt DATETIME2(3),
            @UsedAt DATETIME2(3), @RevokedAt DATETIME2(3);

    BEGIN TRANSACTION;

    /* Only a row that carries a user can hold a token (CK_StaffPasswordResets_Token).
       UPDLOCK without HOLDLOCK (PR #171 review): the row lock alone is held to the end of the
       transaction, which is all single use needs; HOLDLOCK would lock a key range of the TokenHash
       index and could deadlock against a new request inserting a hash into that range. */
    SELECT TOP (1)
        @RequestId = RequestId,
        @UserId    = UserId,
        @MailedTo  = Email,
        @ExpiresAt = ExpiresAt,
        @UsedAt    = UsedAt,
        @RevokedAt = RevokedAt
    FROM dbo.StaffPasswordResets WITH (UPDLOCK)
    WHERE TokenHash = @TokenHash AND UserId IS NOT NULL
    ORDER BY RequestId DESC;

    IF @RequestId IS NULL OR @UsedAt IS NOT NULL OR @RevokedAt IS NOT NULL OR @ExpiresAt <= @Now
    BEGIN
        COMMIT TRANSACTION;
        SELECT Outcome = N'Invalid', Email = CAST(NULL AS NVARCHAR(100));
        RETURN;
    END

    DECLARE @Email NVARCHAR(100), @IsActive BIT;

    SELECT @Email = Email, @IsActive = IsActive
    FROM dbo.Users WITH (UPDLOCK)
    WHERE ID = @UserId;

    IF ISNULL(@IsActive, 0) = 0
    BEGIN
        COMMIT TRANSACTION;
        SELECT Outcome = N'Inactive', Email = CAST(NULL AS NVARCHAR(100));
        RETURN;
    END

    /* The link was mailed to the address the user had then. If an admin has since moved the user to
       another address (the old mailbox compromised or handed over), whoever reads the old mailbox must
       not be able to set the password (PR #171 review). */
    IF @MailedTo IS NULL OR @MailedTo <> LOWER(LTRIM(RTRIM(ISNULL(@Email, N''))))
    BEGIN
        UPDATE dbo.StaffPasswordResets SET RevokedAt = @Now WHERE RequestId = @RequestId;
        COMMIT TRANSACTION;
        SELECT Outcome = N'Invalid', Email = CAST(NULL AS NVARCHAR(100));
        RETURN;
    END

    UPDATE dbo.Users
    SET [Password]     = @NewPassword,
        UpdatedDate    = SYSUTCDATETIME(),
        UpdateUserID   = @UserId
    WHERE ID = @UserId;

    UPDATE dbo.StaffPasswordResets
    SET UsedAt = @Now
    WHERE RequestId = @RequestId;

    UPDATE dbo.StaffPasswordResets
    SET RevokedAt = @Now
    WHERE UserId = @UserId AND RequestId <> @RequestId AND UsedAt IS NULL AND RevokedAt IS NULL;

    IF OBJECT_ID('dbo.StaffSignInFailures', 'U') IS NOT NULL
        DELETE FROM dbo.StaffSignInFailures WHERE Email = LOWER(LTRIM(RTRIM(@Email)));

    COMMIT TRANSACTION;

    SELECT Outcome = N'Reset', Email = @Email;
END
GO
