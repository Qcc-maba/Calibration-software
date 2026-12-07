/*
    dbo.CreateUserRecord                                                                   MBA-1005
    ---------------------------------------------------------------------------------------------
    Captured from STAGE 06/12 (identical length on PROD). MBA-1005 adds @CanApproveReports, the
    second-signature authorization (dbo.Users.CanApproveReports); default 0.
    The CATCH rethrows (review of PR #100): it used to swallow the error, and the app said "created".

    MBA-1013 adds @FirstNameEng / @LastNameEng (dbo.Users.FirstNameEng / LastNameEng), printed on
    English reports. Optional here (the app makes them required in the form); empty or NULL stores
    NULL. A value given is trimmed and must pass dbo.fnEnglishNameRefusal (54301).
*/
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 14/04/2025
-- Description:	This SP add user
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-148
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[CreateUserRecord]
 @FirstName NVARCHAR(50) = NULL
,@LastName NVARCHAR(50) = NULL
,@Phone NVARCHAR(20) = NULL
,@UserAddress NVARCHAR(200) = NULL
,@Password NVARCHAR(50) = NULL
,@LocationArea NVARCHAR(200) = NULL
,@UserRoleId INT
,@UserStatusId INT
,@Email NVARCHAR(50)
,@DepartmentIdsList NVARCHAR(max) = NULL -- mapped to MainCategories
--,@CertificationIdsList NVARCHAR(max) = NULL
,@LoggedInUserEmail NVARCHAR(50)
,@Stamp NVARCHAR(200) = NULL
,@PositionId INT = NULL
,@CertificationAuthoritiesIdsList NVARCHAR(max) = NULL 
,@CanApproveReports BIT = 0	-- MBA-1005: second-signature authorization
,@FirstNameEng NVARCHAR(200) = NULL	-- MBA-1013: English name for English reports; wider than the
,@LastNameEng NVARCHAR(200) = NULL	-- NVARCHAR(50) column so a long name is refused, not silently cut

/*
EXEC [dbo].[CreateUserRecord]
 @FirstName = 'test11_1'
,@LastName = 'test1'
,@Phone ='911-911-911'
,@UserAddress ='test address1'
,@Password = N'<password>'
,@LocationArea ='test area'
,@UserRoleId ='1'
,@UserStatusId = 56
,@Email ='tes2t@test.com12333'
,@DepartmentIdsList = '1,4,3'
,@CertificationAuthoritiesIdsList ='1,2,3'
,@LoggedInUserEmail = 'sinova_super_admin@gmail.com'
,@Stamp =''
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

if EXISTS (
SELECT 1 FROM [dbo].[Users] as u
WHERE u.Email = @Email
)
THROW 51000, 'User already exists.', 1;

/* MBA-1013: an empty English name is no name; a given one must be valid */
SET @FirstNameEng = NULLIF(LTRIM(RTRIM(@FirstNameEng)), N'');
SET @LastNameEng = NULLIF(LTRIM(RTRIM(@LastNameEng)), N'');

DECLARE @NameRefusal NVARCHAR(200) = COALESCE(
	 IIF(@FirstNameEng IS NULL, NULL, N'First name: ' + dbo.fnEnglishNameRefusal(@FirstNameEng))
	,IIF(@LastNameEng IS NULL, NULL, N'Last name: ' + dbo.fnEnglishNameRefusal(@LastNameEng)));
IF @NameRefusal IS NOT NULL
	THROW 54301, @NameRefusal, 1;

IF @CertificationAuthoritiesIdsList IS NOT NULL
BEGIN
DROP TABLE IF EXISTS #CertificationAuthoritiesIdsList
CREATE TABLE #CertificationAuthoritiesIdsList
(
CalibratorCertificationAuthorityId INT
)

INSERT #CertificationAuthoritiesIdsList(CalibratorCertificationAuthorityId)
SELECT Value FROM dbo.ParseCSVToTable(@CertificationAuthoritiesIdsList)
END


DECLARE @IsActive BIT 

SELECT @IsActive = IIF(StatusDescriptionENG='Active',1,0)
  FROM [dbo].[Statuses] as s
WHERE s.StatusId = @UserStatusId

DROP TABLE IF EXISTS #DepartmentIdsList
CREATE TABLE #DepartmentIdsList
(
DepartmentId INT
)

IF @DepartmentIdsList IS NOT NULL
BEGIN
	INSERT #DepartmentIdsList(DepartmentId)
	SELECT Value FROM dbo.ParseCSVToTable(@DepartmentIdsList)
END

BEGIN TRY

	BEGIN TRAN

	INSERT INTO [dbo].[Users]
			   ([FirstName]
			   ,[LastName]
			   ,[Email]
			   ,[Password]
			   ,[Phone]
			   ,[IsActive]
			   ,[UserAddress]
			   ,[LocationArea]
			   ,[UpdateUserID]
			   ,[Stamp]
			   ,[UserRoleId]
			   ,[PositionId]
			   ,[SourceId]
			   ,[CanApproveReports]
			   ,[FirstNameEng]
			   ,[LastNameEng])
		 VALUES(
			 @FirstName
			,@LastName 
			,@Email 
			,@Password
			,@Phone		
			,@IsActive
			,@UserAddress
			,@LocationArea 
			,@LoggedInUserId
			,@Stamp
			,@UserRoleId
			,@PositionId
			,@SourceId
			,ISNULL(@CanApproveReports, 0)
			,@FirstNameEng
			,@LastNameEng
			)

	DECLARE @Userid INT

	SELECT @Userid = SCOPE_IDENTITY()

	IF @CertificationAuthoritiesIdsList IS NOT NULL
	INSERT [dbo].[CalibratorsToCertificationAuthoritiesAuthorities](CalibratorCertificationAuthorityId,CalibratorId,UpdateUserID)
	SELECT DISTINCT CalibratorCertificationAuthorityId,@Userid,@LoggedInUserId
	FROM #CertificationAuthoritiesIdsList

	INSERT [dbo].[UsersToDepartments](UserId,[MainCategoryId],UpdateUserID)
	SELECT DISTINCT @Userid, DepartmentId,@LoggedInUserId
	FROM #DepartmentIdsList

	COMMIT
END TRY

BEGIN CATCH
/* MBA-1005 (review of PR #100): rethrow. A bare ROLLBACK reported "User created successfully" to the
   app while nothing was saved. */
IF @@TRANCOUNT > 0 ROLLBACK;
THROW;
END CATCH

END
GO
