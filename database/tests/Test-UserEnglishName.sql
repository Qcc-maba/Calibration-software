/*
    Tests for the users' English names                                                    MBA-1013
    ---------------------------------------------------------------------------------------------
    dbo.fnEnglishNameRefusal (the rule), dbo.CreateUserRecord and dbo.EditUserRecord
    (@FirstNameEng / @LastNameEng), and dbo.SetUserEnglishName (the report dialog's and the
    names-only save: replaces the user's own name, fills only missing names of others and only
    when the signed-in user's role allows it, and leaves the rest of the user alone, departments
    included).

    Run against a database where the four objects are deployed. Anything other than 'PASS' in
    Result is a failure. Every write is rolled back; each case runs in a transaction of its own.
    One batch; the last result set is the report.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(150), Actual NVARCHAR(300),
                    Result NVARCHAR(10));
DECLARE @Ret TABLE (ID INT, FirstNameEng NVARCHAR(50), LastNameEng NVARCHAR(50), Saved BIT);
DECLARE @Err INT, @V NVARCHAR(300);

/* ---- the rule --------------------------------------------------------------------------------- */
DECLARE @Names TABLE (Name NVARCHAR(200), Ok BIT);
INSERT @Names VALUES
     (N'Nofar', 1), (N'O''Brien', 1), (N'O' + NCHAR(8217) + N'Brien', 1), (N'Mary-Jane', 1),
     (N'van der Berg', 1), (N'  Nofar  ', 1), (REPLICATE(N'a', 50), 1),
     (NULL, 0), (N'', 0), (N'   ', 0), (N'נופר', 0), (N'José', 0), (N'Nofar1', 0), (N'A.B', 0),
     (N'---', 0), (N'''', 0), (REPLICATE(N'a', 51), 0), (N'Nofar_Y', 0), (N'[a]', 0), (N'50%', 0),
     (N'Nofar!', 0), (N'!', 0);   /* '!' is the LIKE escape character: it must not become allowed */

INSERT @Out
SELECT CONCAT(N'fnEnglishNameRefusal(', ISNULL(N'''' + LEFT(n.Name, 20) + N'''', N'NULL'), N')'),
       IIF(n.Ok = 1, N'NULL (accepted)', N'a refusal'),
       ISNULL(r.Refusal, N'NULL'),
       CASE WHEN (r.Refusal IS NULL AND n.Ok = 1) OR (r.Refusal IS NOT NULL AND n.Ok = 0)
            THEN N'PASS' ELSE N'FAIL' END
FROM @Names AS n
CROSS APPLY (SELECT dbo.fnEnglishNameRefusal(n.Name) AS Refusal) AS r;

/* ---- fixtures ----------------------------------------------------------------------------------
   @Me      an active SuperAdmin (may set anyone's name)
   @Target  an active non-SuperAdmin user with departments (a SuperAdmin may set it, a Calibrator not)
   @Peer    an active Calibrator other than @Target (may set only its own name)                     */
DECLARE @Me NVARCHAR(50), @MeId INT, @Target INT, @Peer NVARCHAR(50), @PeerId INT, @Role INT, @Active INT, @Deps INT;
SELECT TOP (1) @Me = u.Email, @MeId = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'SuperAdmin' AND u.IsActive = 1 AND u.Email IS NOT NULL AND LEN(u.Email) <= 50 AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @Target = ud.UserId
FROM dbo.UsersToDepartments AS ud
JOIN dbo.Users AS u ON u.ID = ud.UserId
JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ud.IsDeleted = 0 AND u.IsActive = 1 AND u.ID <> ISNULL(@MeId, -1)
  AND ur.UserRoleName <> N'SuperAdmin'   /* on STAGE only managers have departments (2026-12-07) */
GROUP BY ud.UserId
ORDER BY COUNT(*) DESC, ud.UserId;
SELECT @Deps = COUNT(*) FROM dbo.UsersToDepartments WHERE UserId = @Target AND IsDeleted = 0;

SELECT TOP (1) @Peer = u.Email, @PeerId = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'Calibrator' AND u.IsActive = 1 AND u.Email IS NOT NULL AND LEN(u.Email) <= 50 AND u.ID > 0
  AND u.ID <> ISNULL(@Target, -1)
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @Role = UserRoleId FROM dbo.UserRoles ORDER BY UserRoleId;
SELECT TOP (1) @Active = StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = N'Active' ORDER BY StatusId;

INSERT @Out SELECT N'fixtures found', N'all found',
       CONCAT(N'superadmin=', @MeId, N' target=', @Target, N' (', @Deps, N' departments) peer=', @PeerId,
              N' role=', @Role, N' status=', @Active),
       IIF(@MeId IS NOT NULL AND @Target IS NOT NULL AND @Deps > 0 AND @PeerId IS NOT NULL AND @Role IS NOT NULL
           AND @Active IS NOT NULL, N'PASS', N'FAIL');

/* ---- the parameters --------------------------------------------------------------------------- */
SELECT @V = STRING_AGG(CONCAT(OBJECT_NAME(p.object_id), N'.', p.name, N':', TYPE_NAME(p.user_type_id), N'(',
                              p.max_length / 2, N')'), N', ')
           WITHIN GROUP (ORDER BY OBJECT_NAME(p.object_id), p.name)
FROM sys.parameters AS p
WHERE p.object_id IN (OBJECT_ID('dbo.CreateUserRecord'), OBJECT_ID('dbo.EditUserRecord'), OBJECT_ID('dbo.SetUserEnglishName'))
  AND p.name IN (N'@FirstNameEng', N'@LastNameEng');
INSERT @Out SELECT N'the English-name parameters are nvarchar(200) on all three procedures',
       N'6 parameters, nvarchar(200)', @V,
       IIF(@V = N'CreateUserRecord.@FirstNameEng:nvarchar(200), CreateUserRecord.@LastNameEng:nvarchar(200), '
              + N'EditUserRecord.@FirstNameEng:nvarchar(200), EditUserRecord.@LastNameEng:nvarchar(200), '
              + N'SetUserEnglishName.@FirstNameEng:nvarchar(200), SetUserEnglishName.@LastNameEng:nvarchar(200)',
           N'PASS', N'FAIL');

IF @MeId IS NOT NULL AND @Target IS NOT NULL AND @PeerId IS NOT NULL AND @Role IS NOT NULL AND @Active IS NOT NULL
BEGIN
    DECLARE @NewEmail NVARCHAR(50) = CONCAT(N'mba1013.test.', ABS(CHECKSUM(NEWID())), N'@example.invalid');

    /* ---- CreateUserRecord -------------------------------------------------------------------- */
    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.CreateUserRecord @FirstName = N'בדיקה', @LastName = N'בדיקה', @UserRoleId = @Role,
             @UserStatusId = @Active, @Email = @NewEmail, @LoggedInUserEmail = @Me,
             @FirstNameEng = N'  Test ', @LastNameEng = N'O''Brien-Smith';
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N']') FROM dbo.Users WHERE Email = @NewEmail;
        INSERT @Out SELECT N'CreateUserRecord stores the English names, trimmed', N'[Test] [O''Brien-Smith]', @V,
               IIF(@V = N'[Test] [O''Brien-Smith]', N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'CreateUserRecord stores the English names, trimmed', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.CreateUserRecord @FirstName = N'בדיקה', @LastName = N'בדיקה', @UserRoleId = @Role,
             @UserStatusId = @Active, @Email = @NewEmail, @LoggedInUserEmail = @Me,
             @FirstNameEng = N'', @LastNameEng = NULL;
        SELECT @V = CONCAT(N'rows=', COUNT(*), N' first=', ISNULL(MAX(FirstNameEng), N'NULL'), N' last=', ISNULL(MAX(LastNameEng), N'NULL'))
        FROM dbo.Users WHERE Email = @NewEmail;
        INSERT @Out SELECT N'CreateUserRecord without English names stores NULL', N'rows=1 first=NULL last=NULL', @V,
               IIF(@V = N'rows=1 first=NULL last=NULL', N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'CreateUserRecord without English names stores NULL', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.CreateUserRecord @FirstName = N'בדיקה', @LastName = N'בדיקה', @UserRoleId = @Role,
             @UserStatusId = @Active, @Email = @NewEmail, @LoggedInUserEmail = @Me,
             @FirstNameEng = N'Test', @LastNameEng = N'בדיקה';
        INSERT @Out SELECT N'CreateUserRecord refuses a Hebrew English name', N'54301', N'no error', N'FAIL';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @V = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'CreateUserRecord refuses a Hebrew English name', N'54301', CONCAT(@Err, N' ', @V),
               IIF(@Err = 54301 AND NOT EXISTS (SELECT 1 FROM dbo.Users WHERE Email = @NewEmail), N'PASS', N'FAIL');
    END CATCH;

    /* ---- EditUserRecord: set, NULL keeps, empty keeps, invalid refused --------------------------- */
    DECLARE @DepList NVARCHAR(MAX) =
        (SELECT STRING_AGG(CAST(MainCategoryId AS NVARCHAR(20)), N',') FROM dbo.UsersToDepartments
         WHERE UserId = @Target AND IsDeleted = 0);

    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.EditUserRecord @UserId = @Target, @LoggedInUserEmail = @Me, @DepartmentIdsList = @DepList,
             @FirstNameEng = N'Edited', @LastNameEng = N'Name';
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N']') FROM dbo.Users WHERE ID = @Target;
        INSERT @Out SELECT N'EditUserRecord sets the English names', N'[Edited] [Name]', @V,
               IIF(@V = N'[Edited] [Name]', N'PASS', N'FAIL');

        EXEC dbo.EditUserRecord @UserId = @Target, @LoggedInUserEmail = @Me, @DepartmentIdsList = @DepList;
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N']') FROM dbo.Users WHERE ID = @Target;
        INSERT @Out SELECT N'EditUserRecord without them keeps them', N'[Edited] [Name]', @V,
               IIF(@V = N'[Edited] [Name]', N'PASS', N'FAIL');

        EXEC dbo.EditUserRecord @UserId = @Target, @LoggedInUserEmail = @Me, @DepartmentIdsList = @DepList,
             @FirstNameEng = N'', @LastNameEng = N'   ';
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N']') FROM dbo.Users WHERE ID = @Target;
        INSERT @Out SELECT N'EditUserRecord with empty names keeps them (no clearing)', N'[Edited] [Name]', @V,
               IIF(@V = N'[Edited] [Name]', N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'EditUserRecord set / keep', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.EditUserRecord @UserId = @Target, @LoggedInUserEmail = @Me, @DepartmentIdsList = @DepList,
             @FirstNameEng = N'José';
        INSERT @Out SELECT N'EditUserRecord refuses an accented English name', N'54301', N'no error', N'FAIL';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @V = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'EditUserRecord refuses an accented English name', N'54301', CONCAT(@Err, N' ', @V),
               IIF(@Err = 54301, N'PASS', N'FAIL');
    END CATCH;

    /* ---- SetUserEnglishName: fills only what is missing, only when the role allows it ---------- */
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.Users SET FirstNameEng = NULL, LastNameEng = NULL WHERE ID IN (@Target, @PeerId);

        /* allowed (SuperAdmin), both missing: saved, departments untouched */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N' Prompt ',
             @LastNameEng = N'Saved', @LoggedInUserEmail = @Me;
        SELECT @V = CONCAT(N'returned [', r.FirstNameEng, N'] [', r.LastNameEng, N'] saved=', r.Saved,
                           N' stored [', u.FirstNameEng, N'] [', u.LastNameEng, N'] departments=',
                           (SELECT COUNT(*) FROM dbo.UsersToDepartments WHERE UserId = @Target AND IsDeleted = 0),
                           N' by=', IIF(u.UpdateUserID = @MeId, N'me', N'other'))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'allowed + missing: saves, trimmed, departments untouched',
               CONCAT(N'returned [Prompt] [Saved] saved=1 stored [Prompt] [Saved] departments=', @Deps, N' by=me'), @V,
               IIF(@V = CONCAT(N'returned [Prompt] [Saved] saved=1 stored [Prompt] [Saved] departments=', @Deps, N' by=me'),
                   N'PASS', N'FAIL');

        /* already stored: kept, returned, nothing written */
        UPDATE dbo.Users SET UpdatedDate = '2000-01-01' WHERE ID = @Target;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'Other',
             @LastNameEng = N'Name', @LoggedInUserEmail = @Me;
        SELECT @V = CONCAT(N'returned [', r.FirstNameEng, N'] [', r.LastNameEng, N'] saved=', r.Saved,
                           N' updated=', CONVERT(NVARCHAR(10), u.UpdatedDate, 120))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'already stored: the stored name is kept and returned',
               N'returned [Prompt] [Saved] saved=0 updated=2000-01-01', @V,
               IIF(@V = N'returned [Prompt] [Saved] saved=0 updated=2000-01-01', N'PASS', N'FAIL');

        /* one missing, one blank: only those are filled */
        UPDATE dbo.Users SET FirstNameEng = N'Keep', LastNameEng = N'   ' WHERE ID = @Target;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'Other',
             @LastNameEng = N'Filled', @LoggedInUserEmail = @Me;
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N'] saved=', Saved) FROM @Ret;
        INSERT @Out SELECT N'partly missing: only the missing (or blank) name is filled', N'[Keep] [Filled] saved=1', @V,
               IIF(@V = N'[Keep] [Filled] saved=1', N'PASS', N'FAIL');

        /* not allowed (a Calibrator may manage no role): nothing written */
        UPDATE dbo.Users SET FirstNameEng = NULL, LastNameEng = NULL WHERE ID = @Target;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'Peer',
             @LastNameEng = N'Typed', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'returned [', ISNULL(r.FirstNameEng, N'NULL'), N'] [', ISNULL(r.LastNameEng, N'NULL'),
                           N'] saved=', r.Saved, N' stored [', ISNULL(u.FirstNameEng, N'NULL'), N']')
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'role not allowed: nothing written, report uses the typed name',
               N'returned [NULL] [NULL] saved=0 stored [NULL]', @V,
               IIF(@V = N'returned [NULL] [NULL] saved=0 stored [NULL]', N'PASS', N'FAIL');

        /* the user themselves, whatever the role */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Self',
             @LastNameEng = N'Named', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N'] saved=', Saved) FROM @Ret;
        INSERT @Out SELECT N'the user themselves may set their own name', N'[Self] [Named] saved=1', @V,
               IIF(@V = N'[Self] [Named] saved=1', N'PASS', N'FAIL');

        /* app PR #255 review: one's own existing name is REPLACED (not only filled in) */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Renamed',
             @LastNameEng = N'Named', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'returned [', r.FirstNameEng, N'] [', r.LastNameEng, N'] saved=', r.Saved,
                           N' stored [', u.FirstNameEng, N'] by=', IIF(u.UpdateUserID = @PeerId, N'self', N'other'))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'own existing name: replaced', N'returned [Renamed] [Named] saved=1 stored [Renamed] by=self', @V,
               IIF(@V = N'returned [Renamed] [Named] saved=1 stored [Renamed] by=self', N'PASS', N'FAIL');

        /* the same name again: nothing written */
        UPDATE dbo.Users SET UpdatedDate = '2000-01-01' WHERE ID = @PeerId;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N' Renamed ',
             @LastNameEng = N'Named', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'saved=', r.Saved, N' updated=', CONVERT(NVARCHAR(10), u.UpdatedDate, 120))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'own name unchanged (after trim): nothing written', N'saved=0 updated=2000-01-01', @V,
               IIF(@V = N'saved=0 updated=2000-01-01', N'PASS', N'FAIL');

        /* a change in letter case only is a change */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'RENAMED',
             @LastNameEng = N'Named', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(r.FirstNameEng, N' saved=', r.Saved) FROM @Ret AS r;
        INSERT @Out SELECT N'own name: a case-only change is saved', N'RENAMED saved=1', @V,
               IIF(@V COLLATE Latin1_General_100_BIN2 = N'RENAMED saved=1', N'PASS', N'FAIL');

        /* a stored trailing space is corrected */
        UPDATE dbo.Users SET LastNameEng = N'Named ' WHERE ID = @PeerId;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'RENAMED',
             @LastNameEng = N'Named', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'saved=', r.Saved, N' bytes=', DATALENGTH(u.LastNameEng))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'own name: a stored trailing space is corrected', N'saved=1 bytes=10', @V,
               IIF(@V = N'saved=1 bytes=10', N'PASS', N'FAIL');

        /* someone else's existing name is still NOT replaced, even by a SuperAdmin */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Admin',
             @LastNameEng = N'Typed', @LoggedInUserEmail = @Me;
        SELECT @V = CONCAT(r.FirstNameEng, N' saved=', r.Saved) FROM @Ret AS r;
        INSERT @Out SELECT N'another user''s existing name: kept, even for a SuperAdmin', N'RENAMED saved=0', @V,
               IIF(@V COLLATE Latin1_General_100_BIN2 = N'RENAMED saved=0', N'PASS', N'FAIL');

        /* review of PR #117: the report dialog for oneself with half a name stored. The dialog
           pre-fills the stored half; the user's own name is what they leave in both fields
           (user decision 2026-12-10), whether the stored half is kept or edited. */
        UPDATE dbo.Users SET FirstNameEng = N'Keep', LastNameEng = NULL WHERE ID = @PeerId;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Keep',
             @LastNameEng = N'Filled', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N'] saved=', Saved) FROM @Ret;
        INSERT @Out SELECT N'own half name, stored half left as is: the missing half is filled', N'[Keep] [Filled] saved=1', @V,
               IIF(@V = N'[Keep] [Filled] saved=1', N'PASS', N'FAIL');

        UPDATE dbo.Users SET FirstNameEng = N'Keep', LastNameEng = NULL WHERE ID = @PeerId;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Edited',
             @LastNameEng = N'Filled', @LoggedInUserEmail = @Peer;
        SELECT @V = CONCAT(N'[', FirstNameEng, N'] [', LastNameEng, N'] saved=', Saved) FROM @Ret;
        INSERT @Out SELECT N'own half name, stored half edited: both are the typed names', N'[Edited] [Filled] saved=1', @V,
               IIF(@V = N'[Edited] [Filled] saved=1', N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'SetUserEnglishName fill / keep / role', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    /* review of PR #117: an e-mail shared by two users is refused (54305), and nothing is written */
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.Users SET FirstNameEng = N'Stored', LastNameEng = N'Name' WHERE ID = @PeerId;
        UPDATE dbo.Users SET Email = @Peer WHERE ID = @Target;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @PeerId, @FirstNameEng = N'Hijack',
             @LastNameEng = N'Name', @LoggedInUserEmail = @Peer;
        INSERT @Out SELECT N'a shared signed-in e-mail is refused', N'54305', N'no error', N'FAIL';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @V = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'a shared signed-in e-mail is refused', N'54305', CONCAT(@Err, N' ', @V),
               IIF(@Err = 54305, N'PASS', N'FAIL');
    END CATCH;

    /* refusals: empty, invalid, no such user, unknown signed-in user */
    DECLARE @Cases TABLE (Seq INT IDENTITY, Test NVARCHAR(100), UserId INT, F NVARCHAR(200), L NVARCHAR(200),
                          Email NVARCHAR(50), Expected INT);
    INSERT @Cases (Test, UserId, F, L, Email, Expected) VALUES
         (N'SetUserEnglishName refuses an empty last name', @Target, N'Prompt', N'', @Me, 54301)
        ,(N'SetUserEnglishName refuses a NULL first name', @Target, NULL, N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses digits', @Target, N'Prompt2', N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses a 51-character name', @Target, REPLICATE(N'a', 51), N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses an invalid name even when the role may not save', @Target, N'Prompt2', N'Saved', @Peer, 54301)
        ,(N'SetUserEnglishName refuses an unknown user', -987654, N'Prompt', N'Saved', @Me, 54302)
        ,(N'SetUserEnglishName refuses an unknown signed-in e-mail', @Target, N'Prompt', N'Saved', N'nobody@example.invalid', 54303);

    DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Cases),
            @T NVARCHAR(100), @U INT, @F NVARCHAR(200), @L NVARCHAR(200), @E NVARCHAR(50), @X INT;
    WHILE @i <= @n
    BEGIN
        SELECT @T = Test, @U = UserId, @F = F, @L = L, @E = Email, @X = Expected FROM @Cases WHERE Seq = @i;
        BEGIN TRY
            BEGIN TRAN;
            UPDATE dbo.Users SET FirstNameEng = NULL, LastNameEng = NULL WHERE ID = @Target;
            DELETE @Ret;
            INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @U, @FirstNameEng = @F, @LastNameEng = @L,
                 @LoggedInUserEmail = @E;
            INSERT @Out SELECT @T, CAST(@X AS NVARCHAR(10)), N'no error', N'FAIL';
            ROLLBACK;
        END TRY
        BEGIN CATCH
            SELECT @Err = ERROR_NUMBER(), @V = ERROR_MESSAGE();
            IF @@TRANCOUNT > 0 ROLLBACK;
            INSERT @Out SELECT @T, CAST(@X AS NVARCHAR(10)), CONCAT(@Err, N' ', @V), IIF(@Err = @X, N'PASS', N'FAIL');
        END CATCH;
        SET @i += 1;
    END;

    /* ---- the role table, row by row (review of PR #102) ---------------------------------------
       STAGE has no active user of several roles, so each case gives @Peer (caller) and @Target the
       roles it needs inside its own transaction, by role NAME (ids differ between STAGE and PROD),
       and rolls back. Expected = may the caller save the target's name. */
    DECLARE @Roles TABLE (Seq INT IDENTITY, Caller NVARCHAR(100), TargetRole NVARCHAR(100), Expected BIT);
    INSERT @Roles (Caller, TargetRole, Expected) VALUES
         (N'SuperAdmin',       N'SuperAdmin',       1)
        ,(N'SuperAdmin',       N'OperationManager', 1)
        ,(N'OperationManager', N'LogisticsManager', 1)
        ,(N'OperationManager', N'TeamLeader',       1)
        ,(N'OperationManager', N'Calibrator',       1)
        ,(N'OperationManager', N'Customer',         1)
        ,(N'OperationManager', N'OperationManager', 0)
        ,(N'OperationManager', N'SuperAdmin',       0)
        ,(N'LogisticsManager', N'TeamLeader',       1)
        ,(N'LogisticsManager', N'Driver',           1)
        ,(N'LogisticsManager', N'LogisticsManager', 0)
        ,(N'LogisticsManager', N'OperationManager', 0)
        ,(N'TeamLeader',       N'Coordinator',      1)
        ,(N'TeamLeader',       N'Calibrator',       1)
        ,(N'TeamLeader',       N'ExternalValidator',1)
        ,(N'TeamLeader',       N'TeamLeader',       0)
        ,(N'TeamLeader',       N'LogisticsManager', 0)
        ,(N'Coordinator',      N'Calibrator',       1)
        ,(N'Coordinator',      N'Coordinator',      0)
        ,(N'Coordinator',      N'Packing',          0)
        ,(N'Calibrator',       N'Calibrator',       0)
        ,(N'CustomerSupport',  N'Calibrator',       0)
        ,(N'Packing',          N'Driver',           0)
        ,(N'Customer',         N'Customer',         0);

    DECLARE @CallerRoleId INT, @TargetRoleId INT, @CallerName NVARCHAR(100), @TargetName NVARCHAR(100), @Exp BIT;
    SELECT @i = 1, @n = COUNT(*) FROM @Roles;
    WHILE @i <= @n
    BEGIN
        SELECT @CallerName = Caller, @TargetName = TargetRole, @Exp = Expected FROM @Roles WHERE Seq = @i;
        SELECT @CallerRoleId = UserRoleId FROM dbo.UserRoles WHERE UserRoleName = @CallerName;
        SELECT @TargetRoleId = UserRoleId FROM dbo.UserRoles WHERE UserRoleName = @TargetName;
        SET @T = CONCAT(N'role table: ', @CallerName, N' -> ', @TargetName);
        IF @CallerRoleId IS NULL OR @TargetRoleId IS NULL
            INSERT @Out SELECT @T, N'both roles exist', CONCAT(N'caller=', @CallerRoleId, N' target=', @TargetRoleId), N'FAIL';
        ELSE
        BEGIN TRY
            BEGIN TRAN;
            UPDATE dbo.Users SET UserRoleId = @CallerRoleId WHERE ID = @PeerId;
            UPDATE dbo.Users SET UserRoleId = @TargetRoleId, FirstNameEng = NULL, LastNameEng = NULL WHERE ID = @Target;
            DELETE @Ret;
            INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'Role',
                 @LastNameEng = N'Check', @LoggedInUserEmail = @Peer;
            SELECT @V = CONCAT(N'saved=', r.Saved, N' stored=', ISNULL(u.FirstNameEng, N'NULL'))
            FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
            ROLLBACK;
            INSERT @Out SELECT @T, IIF(@Exp = 1, N'saved=1 stored=Role', N'saved=0 stored=NULL'), @V,
                   IIF(@V = IIF(@Exp = 1, N'saved=1 stored=Role', N'saved=0 stored=NULL'), N'PASS', N'FAIL');
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            INSERT @Out SELECT @T, N'no error', ERROR_MESSAGE(), N'FAIL';
        END CATCH;
        SET @i += 1;
    END;
END;

SELECT Seq, Result, Test, Expected, Actual FROM @Out ORDER BY Seq;
