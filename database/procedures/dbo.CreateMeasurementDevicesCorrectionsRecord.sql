-- MBA-1020: exception to the UTC rule. MeasurementDevicesCorrections.CreatedDate stays kyulan's local
-- (Israel) time because it is the SSIS watermark, so a row saved without @DateAdded gets Israel now.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 24/03/2025
-- Description:	This SP should add MeasurementDevicesCorrections
-- JiraLink: 
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[CreateMeasurementDevicesCorrectionsRecord]
	@Value1 [decimal](25, 15),
	@Value2 [decimal](25, 15) = NULL,
	@Deviation [decimal](35, 15),
	@Note [NVARCHAR](300) = NULL,
	@MeasurementDeviceId [int] = NULL,
	@MeasurementId [int] = NULL,
	@UnitID [int] = NULL,
	@DateAdded [datetime] = NULL,
	@CorVersion [int] = NULL,
	@DepartmentId [int] = NULL, -- was remapped to MainCategoryId
	@Equation [NVARCHAR](300) = NULL

/*
EXEC [dbo].[CreateMeasurementDevicesCorrectionsRecord] 
   @Value1 = 10.044444444
  ,@Value2 = 1
  ,@Deviation = 0.3333333333333
  --rest parameters are optional
  ,@Note =N'Test'
  ,@MeasurementDeviceId = 1
  ,@MeasurementId = 1
  ,@UnitID = 1
  ,@DateAdded = '2025-03-24 10:47:01.317'
  ,@CorVersion = 0
  ,@DepartmentId = 4
  ,@Equation = 'x * (0.0)  + 0.0'
*/

AS
BEGIN

SET NOCOUNT ON;


IF NOT EXISTS (
SELECT 1 FROM [dbo].MeasurementDevices WHERE ID = @MeasurementDeviceId
) AND @MeasurementDeviceId IS NOT NULL
THROW 51000, 'Incorrect MeasurementDeviceId value provided.', 1;


IF NOT EXISTS(
SELECT 1 FROM [dbo].Measurements WHERE ID = @MeasurementId
)AND @MeasurementId IS NOT NULL
THROW 51000, 'Incorrect Measurement value provided.', 1;

IF NOT EXISTS(
SELECT 1 FROM [dbo].[MeasurementDeviceUnits] WHERE MeasurementDeviceUnitId = @UnitID
)AND @UnitID IS NOT NULL
THROW 51000, 'Incorrect UnitID value provided.', 1;

IF NOT EXISTS(
SELECT 1 FROM [dbo].[MainCategories] WHERE ID = @DepartmentId
)AND @DepartmentId IS NOT NULL
THROW 51000, 'Incorrect DepartmentId value provided.', 1;

IF EXISTS(
SELECT 1 FROM [dbo].[MeasurementDevicesCorrections]
WHERE 
Value1 = @Value1	
AND COALESCE(Value2,-1) = COALESCE(@Value2,-1)
AND Deviation = @Deviation
)
THROW 51000, 'Measurement device corrections already exists.', 1;

INSERT INTO [dbo].[MeasurementDevicesCorrections]
           ([Value1]
           ,[Value2]
           ,[Deviation]
           ,[Note]
           ,[MeasurementDevicesId]
           ,[MeasurementId]
           ,[UnitID]
           ,[CreatedDate]
           ,[CorVersion]
           ,[MainCategoryId]
           ,[Equation])
     VALUES
           (@Value1
           ,@Value2
           ,@Deviation
           ,@Note
           ,@MeasurementDeviceId
           ,@MeasurementId
           ,@UnitID
           ,COALESCE(@DateAdded,dbo.fnIsraelNow())
           ,@CorVersion
           ,@DepartmentId
           ,@Equation
		   )
END
GO
