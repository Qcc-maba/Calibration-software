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
CREATE OR ALTER PROCEDURE [dbo].[DeleteEquipmentsRecord]
@EquipmentsIDs NVARCHAR(MAX),
@LoggedInUserEmail NVARCHAR(50) = NULL
/*
EXEC [dbo].[DeleteEquipmentsRecord] 
   @EquipmentsIDs = '88,87'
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

DROP TABLE IF EXISTS #EquipmentsIDs
CREATE TABLE #EquipmentsIDs
(
EquipmentId INT PRIMARY KEY
)

INSERT #EquipmentsIDs(EquipmentId)
SELECT Value FROM dbo.ParseCSVToTable(@EquipmentsIDs)
BEGIN TRY
	BEGIN TRAN

	UPDATE ce 
	SET ce.UpdatedDate = SYSUTCDATETIME(), ce.IsDeleted = 1, ce.UpdateUserID = @LoggedInUserId
	FROM dbo.CarsToEquipment as ce
	JOIN #EquipmentsIDs as d ON ce.MeasurementDeviceId = d.EquipmentId

	UPDATE c 
	SET c.UpdateDate = SYSUTCDATETIME(), c.IsDeleted = 1,c.UpdateUserID = @LoggedInUserId
	FROM [dbo].[MeasurementDevices] as c
	JOIN #EquipmentsIDs as d ON c.ID = d.EquipmentId


	COMMIT 
END TRY

BEGIN CATCH
ROLLBACK
END CATCH

END
GO
