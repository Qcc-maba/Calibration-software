/*
    Tests for the users' English names                                                    MBA-1013
    ---------------------------------------------------------------------------------------------
    dbo.fnEnglishNameRefusal (the rule), dbo.CreateUserRecord and dbo.EditUserRecord
    (@FirstNameEng / @LastNameEng), and dbo.SetUserEnglishName (the report prompt's save, which must
    leave the rest of the user alone, departments included).

    Run against a database where the four objects are deployed. Anything other than 'PASS' in
    Result is a failure. Every write is rolled back; each case runs in a transaction of its own.
    One batch; the last result set is the report.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(150), Actual NVARCHAR(300),
                    Result NVARCHAR(10));
DECLARE @Ret TABLE (ID INT, FirstNameEng NVARCHAR(50), LastNameEng NVARCHAR(50));
DECLARE @Err INT, @V NVARCHAR(300);

/* ---- the rule --------------------------------------------------------------------------------- */
DECLARE @Names TABLE (Name NVARCHAR(200), Ok BIT);
INSERT @Names VALUES
     (N'Nofar', 1), (N'O''Brien', 1), (N'O' + NCHAR(8217) + N'Brien', 1), (N'Mary-Jane', 1),
     (N'van der Berg', 1), (N'  Nofar  ', 1), (REPLICATE(N'a', 50), 1),
     (NULL, 0), (N'', 0), (N'   ', 0), (N'נופר', 0), (N'José', 0), (N'Nofar1', 0), (N'A.B', 0),
     (N'---', 0), (N'''', 0), (REPLICATE(N'a', 51), 0), (N'Nofar_Y', 0), (N'[a]', 0), (N'50%', 0);

INSERT @Out
SELECT CONCAT(N'fnEnglishNameRefusal(', ISNULL(N'''' + LEFT(n.Name, 20) + N'''', N'NULL'), N')'),
       IIF(n.Ok = 1, N'NULL (accepted)', N'a refusal'),
       ISNULL(r.Refusal, N'NULL'),
       CASE WHEN (r.Refusal IS NULL AND n.Ok = 1) OR (r.Refusal IS NOT NULL AND n.Ok = 0)
            THEN N'PASS' ELSE N'FAIL' END
FROM @Names AS n
CROSS APPLY (SELECT dbo.fnEnglishNameRefusal(n.Name) AS Refusal) AS r;

/* ---- fixtures: a signed-in user, and a user with departments to edit ---------------------------- */
DECLARE @Me NVARCHAR(50), @MeId INT, @Target INT, @Role INT, @Active INT, @Deps INT;
SELECT TOP (1) @Me = u.Email, @MeId = u.ID
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND LEN(u.Email) <= 50 AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @Target = ud.UserId
FROM dbo.UsersToDepartments AS ud JOIN dbo.Users AS u ON u.ID = ud.UserId
WHERE ud.IsDeleted = 0 AND u.IsActive = 1
GROUP BY ud.UserId
ORDER BY COUNT(*) DESC, ud.UserId;
SELECT @Deps = COUNT(*) FROM dbo.UsersToDepartments WHERE UserId = @Target AND IsDeleted = 0;

SELECT TOP (1) @Role = UserRoleId FROM dbo.UserRoles ORDER BY UserRoleId;
SELECT TOP (1) @Active = StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = N'Active' ORDER BY StatusId;

INSERT @Out SELECT N'fixtures found', N'all found',
       CONCAT(N'me=', @MeId, N' target=', @Target, N' (', @Deps, N' departments) role=', @Role, N' status=', @Active),
       IIF(@MeId IS NOT NULL AND @Target IS NOT NULL AND @Deps > 0 AND @Role IS NOT NULL AND @Active IS NOT NULL,
           N'PASS', N'FAIL');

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

IF @MeId IS NOT NULL AND @Target IS NOT NULL AND @Role IS NOT NULL AND @Active IS NOT NULL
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

    /* ---- SetUserEnglishName ------------------------------------------------------------------ */
    BEGIN TRY
        BEGIN TRAN;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N' Prompt ',
             @LastNameEng = N'Saved', @LoggedInUserEmail = @Me;
        SELECT @V = CONCAT(N'returned [', r.FirstNameEng, N'] [', r.LastNameEng, N'] stored [', u.FirstNameEng,
                           N'] [', u.LastNameEng, N'] departments=',
                           (SELECT COUNT(*) FROM dbo.UsersToDepartments WHERE UserId = @Target AND IsDeleted = 0),
                           N' by=', IIF(u.UpdateUserID = @MeId, N'me', N'other'))
        FROM @Ret AS r JOIN dbo.Users AS u ON u.ID = r.ID;
        INSERT @Out SELECT N'SetUserEnglishName saves the names and leaves the departments',
               CONCAT(N'returned [Prompt] [Saved] stored [Prompt] [Saved] departments=', @Deps, N' by=me'), @V,
               IIF(@V = CONCAT(N'returned [Prompt] [Saved] stored [Prompt] [Saved] departments=', @Deps, N' by=me'),
                   N'PASS', N'FAIL');

        /* the same names again change nothing */
        UPDATE dbo.Users SET UpdatedDate = '2000-01-01' WHERE ID = @Target;
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'Prompt',
             @LastNameEng = N'Saved', @LoggedInUserEmail = @Me;
        SELECT @V = CONVERT(NVARCHAR(30), UpdatedDate, 120) FROM dbo.Users WHERE ID = @Target;
        INSERT @Out SELECT N'SetUserEnglishName with the same names writes nothing', N'2000-01-01 00:00:00', @V,
               IIF(@V = N'2000-01-01 00:00:00', N'PASS', N'FAIL');

        /* a case-only change is a change */
        DELETE @Ret;
        INSERT @Ret EXEC dbo.SetUserEnglishName @UserId = @Target, @FirstNameEng = N'PROMPT',
             @LastNameEng = N'Saved', @LoggedInUserEmail = @Me;
        SELECT @V = FirstNameEng FROM dbo.Users WHERE ID = @Target;
        INSERT @Out SELECT N'SetUserEnglishName saves a case-only change', N'PROMPT', @V,
               IIF(@V COLLATE Latin1_General_100_BIN2 = N'PROMPT', N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'SetUserEnglishName saves', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    /* refusals: empty, invalid, no such user, unknown signed-in user */
    DECLARE @Cases TABLE (Seq INT IDENTITY, Test NVARCHAR(100), UserId INT, F NVARCHAR(200), L NVARCHAR(200),
                          Email NVARCHAR(50), Expected INT);
    INSERT @Cases (Test, UserId, F, L, Email, Expected) VALUES
         (N'SetUserEnglishName refuses an empty last name (no clearing)', @Target, N'Prompt', N'', @Me, 54301)
        ,(N'SetUserEnglishName refuses a NULL first name', @Target, NULL, N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses digits', @Target, N'Prompt2', N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses a 51-character name', @Target, REPLICATE(N'a', 51), N'Saved', @Me, 54301)
        ,(N'SetUserEnglishName refuses an unknown user', -987654, N'Prompt', N'Saved', @Me, 54302)
        ,(N'SetUserEnglishName refuses an unknown signed-in e-mail', @Target, N'Prompt', N'Saved', N'nobody@example.invalid', 54303);

    DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Cases),
            @T NVARCHAR(100), @U INT, @F NVARCHAR(200), @L NVARCHAR(200), @E NVARCHAR(50), @X INT;
    WHILE @i <= @n
    BEGIN
        SELECT @T = Test, @U = UserId, @F = F, @L = L, @E = Email, @X = Expected FROM @Cases WHERE Seq = @i;
        BEGIN TRY
            BEGIN TRAN;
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
END;

SELECT Seq, Result, Test, Expected, Actual FROM @Out ORDER BY Seq;
