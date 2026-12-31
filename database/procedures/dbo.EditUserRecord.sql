-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.EditUserRecord                                                                     MBA-1005
    ---------------------------------------------------------------------------------------------
    Captured from STAGE 06/12 (identical length on PROD) and changed for MBA-1005:
      - @CanApproveReports: the second-signature authorization (dbo.Users.CanApproveReports), set by
        the checkbox in user management. NULL leaves it.
      - @WelcomeEmailSentDate defaults to NULL. It had no default and the app never sends it, so the
        user dialog's save could not succeed.
      - The CATCH rethrows instead of swallowing the error.
      - No @UserStatusId keeps IsActive (review of PR #100). It defaulted to 1 and reactivated the
        user; the app always sends the status, so its saves are unchanged.

    MBA-1013 adds @FirstNameEng / @LastNameEng (dbo.Users.FirstNameEng / LastNameEng), printed on
    English reports. NULL or empty keeps the stored name: an English name cannot be cleared. A value
    given is trimmed and must pass dbo.fnEnglishNameRefusal (54301). To set only the English name,
    call dbo.SetUserEnglishName, not this procedure (see the next paragraph).

    Not safe for a partial call: a NULL @DepartmentIdsList removes every department of the user.
    That is how the app clears them (buildSqlParams drops '', so an empty list arrives as NULL),
    so it stays. To change one field, send the user's full record.
*/
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 15/04/2025
-- Description:	This SP edit user data
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-148
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[EditUserRecord]
 @FirstName NVARCHAR(50) = NULL
,@LastName NVARCHAR(50) = NULL
,@Phone NVARCHAR(20) = NULL
,@UserAddress NVARCHAR(200) = NULL
,@Password NVARCHAR(50) = NULL
,@LocationArea NVARCHAR(200) = NULL
,@UserRoleId int = NULL
,@UserStatusId INT = NULL
,@Email NVARCHAR(50) = NULL
,@DepartmentIdsList NVARCHAR(max) = NULL -- mapped to main category
--,@CertificationIdsList NVARCHAR(max) = NULL
,@LoggedInUserEmail NVARCHAR(50)
,@UserId INT
,@Stamp NVARCHAR(200) = NULL
,@PositionId INT = NULL
,@CertificationAuthoritiesIdsList NVARCHAR(max) = NULL 
,@WelcomeEmailSentDate DATETIME2(0) = NULL	-- MBA-1005: had no default, so every call from the app's user dialog (which never sends it) failed
,@CanApproveReports BIT = NULL			-- MBA-1005: second-signature authorization; NULL leaves it
,@FirstNameEng NVARCHAR(200) = NULL		-- MBA-1013: NULL or empty keeps it; wider than the NVARCHAR(50)
,@LastNameEng NVARCHAR(200) = NULL		-- column so a long name is refused, not silently cut
/*
EXEC [dbo].[EditUserRecord]
 @FirstName = 'test1'
,@LastName = 'test1'
,@Phone ='911-911-911'
,@UserAddress ='test address'
,@Password = N'<new password>'
,@LocationArea ='test area'
,@UserRoleId =1
,@Email ='tes2t@test.com1234'
,@UserStatusId = 55
,@DepartmentIdsList = '1'
,@CertificationAuthoritiesIdsList ='1,2,3'
,@LoggedInUserEmail = 'sinova_super_admin@gmail.com'
,@UserId =18
*/

AS
BEGIN

SET NOCOUNT ON;

DECLARE @LoggedInUserId INT 
DECLARE @SourceId TINYINT

SELECT 
 @LoggedInUserId  = d.UserId 
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

IF NOT EXISTS (
SELECT 1 FROM [dbo].[Users] as u
WHERE u.ID = @UserId
)
THROW 51000, 'User not exists.', 1;

/* MBA-1013: empty means "keep", like NULL; a given English name must be valid */
SET @FirstNameEng = NULLIF(LTRIM(RTRIM(@FirstNameEng)), N'');
SET @LastNameEng = NULLIF(LTRIM(RTRIM(@LastNameEng)), N'');

DECLARE @NameRefusal NVARCHAR(200) = COALESCE(
 IIF(@FirstNameEng IS NULL, NULL, N'First name: ' + dbo.fnEnglishNameRefusal(@FirstNameEng))
,IIF(@LastNameEng IS NULL, NULL, N'Last name: ' + dbo.fnEnglishNameRefusal(@LastNameEng)));
IF @NameRefusal IS NOT NULL
	THROW 54301, @NameRefusal, 1;

DROP TABLE IF EXISTS #CertificationAuthoritiesIdsList
CREATE TABLE #CertificationAuthoritiesIdsList
(
CertificationAuthorityId INT
)

IF @CertificationAuthoritiesIdsList IS NOT NULL
INSERT #CertificationAuthoritiesIdsList(CertificationAuthorityId)
SELECT Value FROM dbo.ParseCSVToTable(@CertificationAuthoritiesIdsList)

DROP TABLE IF EXISTS #UserRoles
CREATE TABLE #UserRoles
(
UserRoleId INT
)


DECLARE @IsActive BIT   /* NULL: no @UserStatusId, keep the stored value (COALESCE below) */

SELECT @IsActive = IIF(StatusDescriptionENG='Active',1,0)
  FROM [dbo].[Statuses] as s
WHERE s.StatusId = @UserStatusId

DROP TABLE IF EXISTS #DepartmentIdsList
CREATE TABLE #DepartmentIdsList
(
DepartmentId INT
)

IF @DepartmentIdsList IS NOT NULL
INSERT #DepartmentIdsList(DepartmentId)
SELECT Value FROM dbo.ParseCSVToTable(@DepartmentIdsList)

BEGIN TRY

	BEGIN TRAN

	UPDATE u
	   SET u.[FirstName] = COALESCE(@FirstName,u.[FirstName])
		  ,u.[LastName] = COALESCE(@LastName,u.[LastName])
		  ,u.[Email] = COALESCE(@Email,u.[Email])
		  ,u.[Password] = COALESCE(@Password,u.[Password])
		  ,u.[Phone] = COALESCE(@Phone,u.[Phone])
		  ,u.[IsActive] = COALESCE(@IsActive,u.[IsActive])
		  ,u.[UpdatedDate] = SYSUTCDATETIME()
		  ,u.[UpdateUserID] = @LoggedInUserId
		  ,u.[UserAddress] = COALESCE(@UserAddress,u.[UserAddress])
		  ,u.[LocationArea] = COALESCE(@LocationArea,u.[LocationArea])
		  ,u.[Stamp] = COALESCE(@Stamp,u.[Stamp])
		  ,u.[UserRoleId] = COALESCE(@UserRoleId,u.[UserRoleId])
		  ,u.[PositionId] = COALESCE(@PositionId,u.[PositionId])
		  ,u.[WelcomeEmailSentDate] = COALESCE(@WelcomeEmailSentDate, u.[WelcomeEmailSentDate])
		  ,u.[CanApproveReports] = COALESCE(@CanApproveReports, u.[CanApproveReports])
		  ,u.[FirstNameEng] = COALESCE(@FirstNameEng, u.[FirstNameEng])
		  ,u.[LastNameEng] = COALESCE(@LastNameEng, u.[LastNameEng])
	FROM [dbo].[Users] as u
	WHERE u.ID = @UserId

	IF @DepartmentIdsList IS NOT NULL
	BEGIN
		UPDATE ud
		SET IsDeleted = 1,UpdateUserID = @LoggedInUserId
		FROM [dbo].[UsersToDepartments] as ud
		LEFT JOIN #DepartmentIdsList as di ON ud.UserId = @UserId and di.DepartmentId = ud.MainCategoryId
		WHERE ud.UserId = @UserId  AND di.DepartmentId IS NULL

		INSERT [dbo].[UsersToDepartments](UserId,MainCategoryId,UpdateUserID)
		SELECT @UserId,di.DepartmentId, @LoggedInUserId
		FROM #DepartmentIdsList as di
		LEFT JOIN [dbo].[UsersToDepartments] as ud ON ud.UserId = @UserId and di.DepartmentId = ud.MainCategoryId AND ud.IsDeleted = 0
		WHERE ud.MainCategoryId IS NULL
	END
	ELSE 
		UPDATE ud
		SET IsDeleted = 1,UpdateUserID = @LoggedInUserId
		FROM [dbo].[UsersToDepartments] as ud
		WHERE ud.UserId = @UserId 

	IF @CertificationAuthoritiesIdsList IS NOT NULL
	BEGIN
	UPDATE ctc
	SET IsDeleted = 1,UpdateUserID = @LoggedInUserId, UpdatedDate = SYSUTCDATETIME()
	FROM [dbo].[CalibratorsToCertificationAuthoritiesAuthorities] as ctc
	LEFT JOIN #CertificationAuthoritiesIdsList as ci ON ctc.CalibratorId = @UserId and ci.CertificationAuthorityId = ctc.CalibratorCertificationAuthorityId 
	WHERE ctc.CalibratorId = @UserId  AND ci.CertificationAuthorityId IS NULL

	INSERT [dbo].[CalibratorsToCertificationAuthoritiesAuthorities](CalibratorCertificationAuthorityId,CalibratorId,UpdateUserID)
	SELECT ci.CertificationAuthorityId,@UserId,@LoggedInUserId
	FROM #CertificationAuthoritiesIdsList as ci
	LEFT JOIN [dbo].[CalibratorsToCertificationAuthoritiesAuthorities] as ctc ON ctc.CalibratorId = @UserId and ci.CertificationAuthorityId = ctc.CalibratorCertificationAuthorityId AND ctc.IsDeleted = 0
	WHERE ctc.CalibratorCertificationAuthorityId IS NULL
	END


	COMMIT
END TRY

BEGIN CATCH
/* MBA-1005: rethrow. A bare ROLLBACK reported success to the app while nothing was saved. */
IF @@TRANCOUNT > 0 ROLLBACK;
THROW;
END CATCH

END
GO
