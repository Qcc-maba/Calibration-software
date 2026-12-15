-- =============================================
-- Function:    dbo.GetSourceFilterByEmail
-- Author:      Eduard Kudlaiev (20/10/2025); MBA-927 change below
-- Description: The signed-in user's id, company (SourceId: 1 = MABA, 2 = SE PHARMA) and customer,
--              looked up by e-mail. No row when the e-mail matches no user.
--
-- MBA-927: adds IsSuperAdmin. SourceId is NULL for two different users - a SuperAdmin (sees every
--   company) and a user whose company cannot be determined (Users.SourceId is empty and the e-mail
--   domain is not in dbo.Source.EmailDomain). dbo.GetWorkPlanData treated both as "no filter", so on
--   STAGE nine staff accounts on gmail / israir.co.il saw SE PHARMA's orders. IsSuperAdmin lets a
--   reader tell them apart: NULL SourceId with IsSuperAdmin = 0 means "unknown company", and the
--   reader must deny, not show everything.
--
--   SourceId itself is unchanged on purpose. 51 modules read this function and the writers among
--   them stamp SourceId onto new rows (CreateUserRecord, CreateOrderWorkPlans, ...), so changing
--   what SourceId returns would change what they write. Measured 2026-12-15: no caller selects *
--   from it, so the extra column reaches no one who does not ask for it.
--
--   Users.SourceId wins over everything else (review of PR #138): it is checked first, then the old
--   sinova% rule (an address starting with "sinova" is MABA), then the e-mail domain. The sinova%
--   rule used to come first, so a stored company could not override it; no user matches sinova% on
--   STAGE or PROD (2026-12-15), so the reorder changes no result today. Setting Users.SourceId is how
--   an administrator gives a staff member on an outside domain (a subcontractor) a company:
--   database/data/Set-UserSource.sql.
-- =============================================
CREATE OR ALTER FUNCTION [dbo].[GetSourceFilterByEmail](@LoggedInUserEmail NVARCHAR(50))
RETURNS TABLE
AS
RETURN
(
SELECT
	u.ID as UserId,
	CASE
		WHEN ur.UserRoleName = N'SuperAdmin' THEN NULL
		ELSE COALESCE(s.SourceId, CASE WHEN u.Email like N'sinova%' THEN 1 END, s1.SourceId)
	END AS SourceId,
	u.CustomerId,
	CAST(CASE WHEN ur.UserRoleName = N'SuperAdmin' THEN 1 ELSE 0 END AS BIT) AS IsSuperAdmin
FROM [dbo].[Users] as u
LEFT JOIN [dbo].[UserRoles] ur ON u.[UserRoleId] = ur.[UserRoleId]
LEFT JOIN [dbo].[Source] as s ON u.SourceId = s.SourceId
LEFT JOIN [dbo].[Source] as s1 ON STUFF(u.Email,1,CHARINDEX('@',u.Email),'') = s1.EmailDomain
WHERE u.Email = @LoggedInUserEmail
)
GO
