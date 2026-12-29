-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 16/04/2025
-- Description:	This SP should delete user record
-- JiraLink: 
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[DeleteUserRecord]
@UserIDs NVARCHAR(MAX),
@LoggedInUserEmail NVARCHAR(50)

/*
EXEC [dbo].[DeleteUserRecord] 
@UserIDs = '0,1,2',
@LoggedInUserEmail = 'sinova_super_admin@gmail.com'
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

DROP TABLE IF EXISTS #UserIDs
CREATE TABLE #UserIDs
(
UserId INT PRIMARY KEY
)

INSERT #UserIDs(UserId)
SELECT Value FROM dbo.ParseCSVToTable(@UserIDs)


UPDATE u 
SET u.UpdatedDate = SYSUTCDATETIME(), u.IsActive = 0, UpdateUserID = @LoggedInUserId
FROM dbo.Users as u
JOIN #UserIDs as d ON u.ID = d.UserId


END
GO
