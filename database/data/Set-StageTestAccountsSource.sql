/*
    Set-StageTestAccountsSource                                                          MBA-927
    ---------------------------------------------------------------------------------------------
    Gives the vendor's (AcidSoft) STAGE test accounts a company in Users.SourceId.

    Why: after MBA-927 dbo.GetWorkPlanData denies (51271) a staff user who is not SuperAdmin and
    has no company. These accounts are on gmail.com, which is not in dbo.Source.EmailDomain, and
    Users.SourceId was empty, so all six were denied - and they include every calibrator on STAGE.
    Users.SourceId wins over the e-mail domain in dbo.GetSourceFilterByEmail.

    Decision (Ezequiel, 2026-12-15): all MABA (1), except AcidSoft_coordinator = SE PHARMA (2), so
    both sides of the separation can be tested. irynag@israir.co.il, ddepart@gmail.com and
    mba1013-test-20261208@example.invalid stay without a company: they are the "denied" cases.

    Rows are addressed by e-mail (Users.ID differs between databases). STAGE only.
    @Apply = 0 (default) reports what would change; @Apply = 1 writes. Idempotent: a second run
    reports nothing to change.
*/
SET NOCOUNT ON;

DECLARE @Apply BIT = 0;

IF DB_NAME() LIKE N'%Prod%'
    THROW 51000, 'Set-StageTestAccountsSource is for STAGE test accounts only: not on PROD.', 1;

DECLARE @Target TABLE (Email NVARCHAR(100) PRIMARY KEY, SourceId TINYINT NOT NULL);
INSERT @Target (Email, SourceId) VALUES
    (N'AcidSoft_team_leader@gmail.com',       1),
    (N'AcidSoft_dep_manager@gmail.com',       1),
    (N'AcidSoft_coordinator@gmail.com',       2),
    (N'AcidSoft_calibrator@gmail.com',        1),
    (N'AcidSoft_calibrator_2@gmail.com',      1),
    (N'AcidSoft_operation_manager@gmail.com', 1);

DECLARE @Plan TABLE (UserId INT, Email NVARCHAR(100), Role NVARCHAR(100), OldSourceId TINYINT, NewSourceId TINYINT, Action NVARCHAR(20));

INSERT @Plan (UserId, Email, Role, OldSourceId, NewSourceId, Action)
SELECT u.ID, t.Email, ur.UserRoleName, u.SourceId, t.SourceId,
       CASE WHEN u.ID IS NULL THEN N'missing'
            WHEN u.SourceId = t.SourceId THEN N'unchanged'
            ELSE N'update' END
FROM @Target AS t
LEFT JOIN dbo.Users AS u ON u.Email = t.Email
LEFT JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId;

IF @Apply = 1
BEGIN
    UPDATE u SET SourceId = p.NewSourceId, UpdatedDate = SYSDATETIME()
    FROM dbo.Users AS u
    JOIN @Plan AS p ON p.UserId = u.ID
    WHERE p.Action = N'update';
END

SELECT p.UserId, p.Email, p.Role, p.OldSourceId, p.NewSourceId,
       IIF(@Apply = 1 AND p.Action = N'update', N'updated', p.Action) AS Action,
       f.SourceId AS ResolvedSourceIdNow
FROM @Plan AS p
OUTER APPLY dbo.GetSourceFilterByEmail(p.Email) AS f
ORDER BY p.Email;
