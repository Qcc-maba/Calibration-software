-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.SetUserEnglishName                                                             MBA-1013
    ---------------------------------------------------------------------------------------------
    Saves a user's English first / last name, and nothing else: the user's own name is replaced,
    anyone else's is only filled in where it is missing.

    Called from the dialog the app shows when an English report is made for a calibrator or an
    approver who has no English name: "Provide an English name for <Hebrew name>", with a "Use
    Hebrew Name" button (decided by the user, 2026-12-07). The name typed there is printed on that
    report and, when the signed-in user's role allows it, saved here, so the dialog does not come
    back for that person. When the role does not allow it, nothing is written (Saved = 0) and the
    name is used for signing that report only (user, 2026-12-07).

    The app makes one call and prints, per name, the stored value when there is one, else the
    typed one: that covers saved, already-stored and not-allowed alike.

    Decisions from the review of PR #102 (user, 2026-12-07):
      - For anyone else, only a missing name is written. A name already stored (set in user
        management, or by another dialog meanwhile) is kept, and is what the procedure returns,
        so the report prints the stored name. Changing someone else's existing name is done in
        user management (EditUserRecord). One's OWN name is the exception (next decision).
      - Who may save: the user themselves, or a role that may manage the user's role in user
        management. The same table as the app's get-assignable-user-roles.ts, matched by
        UserRoleName (never by id):
            SuperAdmin        any role
            OperationManager  LogisticsManager, TeamLeader + the lowest roles
            LogisticsManager  TeamLeader + the lowest roles
            TeamLeader        the lowest roles
            Coordinator       Calibrator
        Lowest roles: Coordinator, Calibrator, CustomerSupport, Packing, Driver, InternalValidator,
        ExternalValidator, Customer. If that table changes in the app, change it here too.

    Decision from the review of app PR #255 (user, 2026-12-10):
      - The user's OWN name is replaced, not only filled in: user management lets everyone edit
        their own English name, and the app must not write dbo.Users itself (it did, with a raw
        UPDATE, because this procedure could not change an existing name and EditUserRecord needs
        the whole record). Written only when it differs, compared exactly (case and trailing
        spaces count), so saving the same name again is Saved = 0.
      - This applies from the report dialog too (review of PR #117, user 2026-12-10): a signer
        making a report for themselves with half a name stored sees the stored half pre-filled,
        and whatever they leave in both fields is their name. It is their own name, which they
        may change in user management anyway.
      - Anyone else's name: unchanged, only missing names, only when the role allows.
      - 54305: the signed-in e-mail belongs to more than one user. The caller's id (and so "self"
        and the role check) comes from that e-mail; with two matches it would be arbitrary, and
        "self" now replaces a stored name. PROD 2026-12-10: 38 shared e-mails (79 users), all
        customers, none of them a staff user, so no one who can sign in to the app is refused.

    It exists because dbo.EditUserRecord is not safe for a partial call: a NULL @DepartmentIdsList
    removes every department of the user, so the dialog cannot use it with only the two names.

    Both names are required, trimmed, and checked by dbo.fnEnglishNameRefusal (54301). The
    parameters are wider than the NVARCHAR(50) columns so that a long name is refused rather than
    silently cut. 54302: no such user. 54303: @LoggedInUserEmail is not a user. 54305: it is
    more than one user.

    Returns ID, FirstNameEng, LastNameEng as stored after the call (NULL when still missing), and
    Saved: 1 = this call wrote at least one of the two names; 0 = nothing written, because the
    names were already there (another user's) or already equal (one's own), or the role may not
    set them.

    No @Apply dry run, on purpose: this is an app write path, like CreateUserRecord and
    EditUserRecord, not a data fix. The house-style dry run is for scripts run by hand.

    EXEC dbo.SetUserEnglishName @UserId = 18, @FirstNameEng = N'Nofar', @LastNameEng = N'Yogev',
         @LoggedInUserEmail = N'someone@mba.co.il';
*/
CREATE OR ALTER PROCEDURE dbo.SetUserEnglishName
     @UserId            INT
    ,@FirstNameEng      NVARCHAR(200)
    ,@LastNameEng       NVARCHAR(200)
    ,@LoggedInUserEmail NVARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* the same lookup as CreateUserRecord / EditUserRecord, but an e-mail shared by two users is
       refused: "self" and the role check both rest on this id (review of PR #117) */
    DECLARE @LoggedInUserId INT, @EmailMatches INT;
    SELECT @LoggedInUserId = MIN(d.UserId), @EmailMatches = COUNT(*)
    FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) AS d;
    IF @EmailMatches = 0 OR @LoggedInUserId IS NULL   /* a row without a user id is no caller either */
        THROW 54303, 'The signed-in user was not found.', 1;
    IF @EmailMatches > 1
        THROW 54305, 'The signed-in e-mail belongs to more than one user.', 1;

    DECLARE @TargetRole NVARCHAR(100), @CallerRole NVARCHAR(100);
    SELECT @TargetRole = ur.UserRoleName
    FROM dbo.Users AS u LEFT JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
    WHERE u.ID = @UserId;
    IF @@ROWCOUNT = 0
        THROW 54302, 'User not exists.', 1;

    SELECT @CallerRole = ur.UserRoleName
    FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
    WHERE u.ID = @LoggedInUserId;

    DECLARE @Lowest TABLE (RoleName NVARCHAR(100) PRIMARY KEY);
    INSERT @Lowest VALUES (N'Coordinator'), (N'Calibrator'), (N'CustomerSupport'), (N'Packing'), (N'Driver'),
                          (N'InternalValidator'), (N'ExternalValidator'), (N'Customer');

    DECLARE @IsSelf BIT = IIF(@LoggedInUserId = @UserId, 1, 0);

    DECLARE @Allowed BIT = CASE
        WHEN @IsSelf = 1 THEN 1
        WHEN @CallerRole = N'SuperAdmin' THEN 1
        WHEN @CallerRole = N'OperationManager'
             AND (@TargetRole IN (N'LogisticsManager', N'TeamLeader') OR @TargetRole IN (SELECT RoleName FROM @Lowest)) THEN 1
        WHEN @CallerRole = N'LogisticsManager'
             AND (@TargetRole = N'TeamLeader' OR @TargetRole IN (SELECT RoleName FROM @Lowest)) THEN 1
        WHEN @CallerRole = N'TeamLeader' AND @TargetRole IN (SELECT RoleName FROM @Lowest) THEN 1
        WHEN @CallerRole = N'Coordinator' AND @TargetRole = N'Calibrator' THEN 1
        ELSE 0 END;

    SET @FirstNameEng = LTRIM(RTRIM(@FirstNameEng));
    SET @LastNameEng = LTRIM(RTRIM(@LastNameEng));

    DECLARE @NameRefusal NVARCHAR(200) = COALESCE(
         N'First name: ' + dbo.fnEnglishNameRefusal(@FirstNameEng)
        ,N'Last name: ' + dbo.fnEnglishNameRefusal(@LastNameEng));
    IF @NameRefusal IS NOT NULL
        THROW 54301, @NameRefusal, 1;

    /* one's own name: replaced when it differs. Anyone else's: only what is missing (an empty or
       blank stored value counts as missing). The '|' sentinel because <> ignores trailing spaces
       even under BIN2. */
    UPDATE u
       SET u.FirstNameEng = IIF(@IsSelf = 1, @FirstNameEng, COALESCE(NULLIF(LTRIM(RTRIM(u.FirstNameEng)), N''), @FirstNameEng))
          ,u.LastNameEng  = IIF(@IsSelf = 1, @LastNameEng,  COALESCE(NULLIF(LTRIM(RTRIM(u.LastNameEng)), N''), @LastNameEng))
          ,u.UpdatedDate  = SYSUTCDATETIME()
          ,u.UpdateUserID = @LoggedInUserId
    FROM dbo.Users AS u
    WHERE u.ID = @UserId
      AND @Allowed = 1
      AND (   (@IsSelf = 1
               AND (   ISNULL(u.FirstNameEng, N'') + N'|' COLLATE Latin1_General_100_BIN2 <> @FirstNameEng + N'|'
                    OR ISNULL(u.LastNameEng, N'')  + N'|' COLLATE Latin1_General_100_BIN2 <> @LastNameEng + N'|'))
           OR (@IsSelf = 0
               AND (NULLIF(LTRIM(RTRIM(u.FirstNameEng)), N'') IS NULL OR NULLIF(LTRIM(RTRIM(u.LastNameEng)), N'') IS NULL)));

    DECLARE @Saved BIT = IIF(@@ROWCOUNT > 0, 1, 0);

    SELECT u.ID, u.FirstNameEng, u.LastNameEng, @Saved AS Saved
    FROM dbo.Users AS u
    WHERE u.ID = @UserId;
END
GO
