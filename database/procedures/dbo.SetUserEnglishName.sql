/*
    dbo.SetUserEnglishName                                                             MBA-1013
    ---------------------------------------------------------------------------------------------
    Saves a user's English first and last name, and nothing else.

    Called from the prompt the app shows when an English report is made for a calibrator or an
    approver who has no English name: "Provide an English name for <Hebrew name>", with a "Use
    Hebrew Name" button (decided by the user, 2026-12-07). The name typed there is printed on that
    report and saved here, so the prompt does not come back for that person.

    It exists because dbo.EditUserRecord is not safe for a partial call: a NULL @DepartmentIdsList
    removes every department of the user, so the prompt cannot use it with only the two names.

    Both names are required, trimmed, and checked by dbo.fnEnglishNameRefusal (54301); an English
    name cannot be cleared. The parameters are wider than the NVARCHAR(50) columns so that a long
    name is refused rather than silently cut. 54302: no such user. 54303: @LoggedInUserEmail is not
    a user. Writing the same name again changes nothing (no UpdatedDate touch).

    Returns the user's ID, FirstNameEng and LastNameEng as stored.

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

    /* the same lookup as CreateUserRecord / EditUserRecord (an assignment, not a subquery: two
       users may share an e-mail, and a subquery would fail with 512) */
    DECLARE @LoggedInUserId INT;
    SELECT @LoggedInUserId = d.UserId FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) AS d;
    IF @LoggedInUserId IS NULL
        THROW 54303, 'The signed-in user was not found.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.Users AS u WHERE u.ID = @UserId)
        THROW 54302, 'User not exists.', 1;

    SET @FirstNameEng = LTRIM(RTRIM(@FirstNameEng));
    SET @LastNameEng = LTRIM(RTRIM(@LastNameEng));

    DECLARE @NameRefusal NVARCHAR(200) = COALESCE(
         N'First name: ' + dbo.fnEnglishNameRefusal(@FirstNameEng)
        ,N'Last name: ' + dbo.fnEnglishNameRefusal(@LastNameEng));
    IF @NameRefusal IS NOT NULL
        THROW 54301, @NameRefusal, 1;

    UPDATE u
       SET u.FirstNameEng = @FirstNameEng
          ,u.LastNameEng  = @LastNameEng
          ,u.UpdatedDate  = GETDATE()
          ,u.UpdateUserID = @LoggedInUserId
    FROM dbo.Users AS u
    WHERE u.ID = @UserId
      AND (   ISNULL(u.FirstNameEng, N'') COLLATE Latin1_General_100_BIN2 <> @FirstNameEng
           OR ISNULL(u.LastNameEng, N'')  COLLATE Latin1_General_100_BIN2 <> @LastNameEng);

    SELECT u.ID, u.FirstNameEng, u.LastNameEng
    FROM dbo.Users AS u
    WHERE u.ID = @UserId;
END
GO
