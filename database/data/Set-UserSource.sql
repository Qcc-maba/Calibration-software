/*
    Set-UserSource                                                                       MBA-927
    ---------------------------------------------------------------------------------------------
    Sets the company (Users.SourceId: 1 = MABA, 2 = SE PHARMA) of one staff user, by e-mail.

    Why: since MBA-927 dbo.GetWorkPlanData refuses (51271) a staff user who is not SuperAdmin and
    whose company cannot be determined: no Users.SourceId, and an e-mail domain that is not in
    dbo.Source.EmailDomain (a subcontractor on gmail, for example). Users.SourceId wins over the
    domain in dbo.GetSourceFilterByEmail, so setting it is the fix. The user screens cannot set it
    yet: dbo.CreateUserRecord stamps the creator's company, which is NULL for a SuperAdmin, and
    dbo.EditUserRecord never writes it. Until the follow-up ticket adds a company field there,
    this script is the documented way.

    Works on STAGE and PROD. Addressed by e-mail, never by Users.ID (ids differ between databases).
    @Apply = 0 (default) shows the user and what would change; @Apply = 1 writes.
    Idempotent: a second run reports 'unchanged'.
*/
SET NOCOUNT ON;

DECLARE @Email    NVARCHAR(100) = N'<user e-mail>';
DECLARE @SourceId TINYINT       = NULL;   -- 1 = MABA, 2 = SE PHARMA
DECLARE @Apply    BIT           = 0;

IF @SourceId IS NULL OR NOT EXISTS (SELECT 1 FROM dbo.Source WHERE SourceId = @SourceId AND NULLIF(EmailDomain, N'') IS NOT NULL)
    THROW 51000, 'Set-UserSource: @SourceId must be a company in dbo.Source (1 = MABA, 2 = SE PHARMA).', 1;

DECLARE @Matches INT = (SELECT COUNT(*) FROM dbo.Users WHERE Email = @Email);
IF @Matches <> 1
BEGIN
    DECLARE @Msg NVARCHAR(400) = CONCAT(N'Set-UserSource: ', @Matches, N' users have that e-mail; expected exactly one.');
    THROW 51000, @Msg, 1;
END;

DECLARE @UserId INT, @Role NVARCHAR(100), @Old TINYINT;
SELECT @UserId = u.ID, @Role = ur.UserRoleName, @Old = u.SourceId
FROM dbo.Users AS u LEFT JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE u.Email = @Email;

DECLARE @Action NVARCHAR(20) = IIF(@Old = @SourceId, N'unchanged', N'update');

IF @Apply = 1 AND @Action = N'update'
BEGIN
    UPDATE dbo.Users SET SourceId = @SourceId, UpdatedDate = SYSDATETIME() WHERE ID = @UserId;
    SET @Action = N'updated';
END;

SELECT @UserId AS UserId, @Email AS Email, @Role AS Role, @Old AS OldSourceId, @SourceId AS NewSourceId,
       @Action AS Action, f.SourceId AS ResolvedSourceIdNow   -- NULL for a SuperAdmin, who sees every company
FROM dbo.GetSourceFilterByEmail(@Email) AS f;
