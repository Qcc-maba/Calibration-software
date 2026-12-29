-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 08/04/2025
-- Description:	This SP should delete car record
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-210
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[DeleteCarRecord]
@CarIDs NVARCHAR(MAX),
@LoggedInUserEmail NVARCHAR(50) = NULL

/*
EXEC [dbo].[DeleteCarRecord] 
   @CarIDs = '88,87'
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

DROP TABLE IF EXISTS #CarIDs
CREATE TABLE #CarIDs
(
CarId INT PRIMARY KEY
)

INSERT #CarIDs(CarId)
SELECT Value FROM dbo.ParseCSVToTable(@CarIDs)

BEGIN TRY
	BEGIN TRAN

	UPDATE ce
	SET ce.UpdatedDate = SYSUTCDATETIME(), ce.IsDeleted = 1, ce.UpdateUserID = @LoggedInUserId
	FROM dbo.CarsToEquipment as ce
	JOIN #CarIDs as d ON ce.CarId = d.CarId

	UPDATE c
	SET c.UpdatedDate = SYSUTCDATETIME(), c.IsDeleted = 1, c.UpdateUserID = @LoggedInUserId
	FROM [dbo].[Cars] as c
	JOIN #CarIDs as d ON c.CarId = d.CarId

	COMMIT 
END TRY

BEGIN CATCH
ROLLBACK
END CATCH
END
GO
