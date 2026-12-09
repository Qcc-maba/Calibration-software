/*
    dbo.fnEnglishNameRefusal                                                           MBA-1013
    ---------------------------------------------------------------------------------------------
    Why @Name cannot be stored as a user's English first or last name, or NULL when it can.

    English reports print the calibrator ("Calibrated by") and the approver ("Approved by") from
    dbo.Users.FirstNameEng / LastNameEng. On 2026-12-07, 2,144 of 2,147 active users on PROD and
    19 of 30 on STAGE had none, so the app asks for them (user dialog, and a prompt when an English
    report is made for a signer without one). The app validates first; this is the same rule on
    the server, so every writer (CreateUserRecord, EditUserRecord, SetUserEnglishName) agrees.

    The rule (Jira MBA-1013): Latin letters, spaces, hyphens and apostrophes only, at least one
    letter, at most 50 characters (the columns are NVARCHAR(50) on STAGE and PROD). The caller
    trims; leading and trailing spaces are not counted here.

    The letter test uses a binary collation: the database collation is accent-insensitive, and
    under it [A-Za-z] would also accept letters such as e-acute.
*/
CREATE OR ALTER FUNCTION dbo.fnEnglishNameRefusal (@Name NVARCHAR(4000))
RETURNS NVARCHAR(200)
AS
BEGIN
    DECLARE @Trimmed NVARCHAR(4000) = LTRIM(RTRIM(@Name));

    IF @Trimmed IS NULL OR @Trimmed = N''
        RETURN N'The English name is empty.';

    IF LEN(@Trimmed) > 50
        RETURN N'The English name is longer than 50 characters.';

    /* allowed: A-Z, a-z, space, apostrophe (' and U+2019), hyphen. The hyphen is escaped: placed
       last in the brackets it was still read as a range here and refused "Mary-Jane". */
    IF @Trimmed COLLATE Latin1_General_100_BIN2 LIKE N'%[^A-Za-z ''' + NCHAR(8217) + N'!-]%' ESCAPE N'!'
        RETURN N'The English name may contain only Latin letters, spaces, hyphens and apostrophes.';

    IF @Trimmed COLLATE Latin1_General_100_BIN2 NOT LIKE N'%[A-Za-z]%'
        RETURN N'The English name must contain at least one Latin letter.';

    RETURN NULL;
END
GO
