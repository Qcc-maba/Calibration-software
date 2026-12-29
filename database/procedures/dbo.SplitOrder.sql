-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 15/05/2025
-- Description:	Split order
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-259
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[SplitOrder]
	@OrderId INT,
    @OrderDetailsIds NVARCHAR(MAX),
	@LoggedInUserEmail NVARCHAR(50) = NULL
AS
BEGIN

SET NOCOUNT ON;

DECLARE @LoggedInUserId INT 
DECLARE @SourceId TINYINT

SELECT 
 @LoggedInUserId  = d.UserId 
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

DECLARE @NewOrderWorkPlanId INT = 0

DROP TABLE IF EXISTS #OrderDetailsIds
CREATE TABLE #OrderDetailsIds
(
OrderDetailsId INT
)
INSERT #OrderDetailsIds(OrderDetailsId)
SELECT DISTINCT f.Value FROM dbo.ParseCSVToTable(@OrderDetailsIds) as f

IF (SELECT COUNT(*) FROM [dbo].[OrderDetails] as od
WHERE od.OrderWorkPlanId = @OrderId
	AND od.OrderDetailId NOT IN(SELECT OrderDetailsId FROM #OrderDetailsIds)) = 0
THROW 51000, 'Order have 1 item. Make no sense to split', 1;

BEGIN TRY

BEGIN TRAN
	
	DECLARE @OrigOrderWorkPlan NVARCHAR(20) = ''

	SELECT @OrigOrderWorkPlan = LEFT([OrderNumber],IIF(CHARINDEX('-', [OrderNumber]) = 0,LEN([OrderNumber]),CHARINDEX('-', [OrderNumber])-1))
	FROM [dbo].[OrderWorkPlans]
	WHERE OrderWorkPlanId = @OrderId

	DECLARE @CntOfOrders INT = 1
	SELECT @CntOfOrders = (SELECT COUNT(*) FROM [dbo].[OrderWorkPlans] WHERE [OrderNumber] LIKE @OrigOrderWorkPlan+'%')

	UPDATE [dbo].[OrderWorkPlans]
	SET [OrderNumber] = 
			CASE 
				WHEN CHARINDEX('-', [OrderNumber]) = 0
					THEN CONCAT (TRIM([OrderNumber]),'-1')
				ELSE [OrderNumber]
			END
		,UpdatedDate = SYSUTCDATETIME()
		,UpdateUserID = @LoggedInUserId
	FROM [dbo].[OrderWorkPlans]
	WHERE OrderWorkPlanId = @OrderId

	INSERT INTO [dbo].[OrderWorkPlans] (
	       [OrderNumber]
		  ,[WorkPlanOpenDate]
		  ,[IsCancelled]
		  ,[CreatedDate]
		  ,[UpdatedDate]
		  ,[CreatedByUserId]
		  ,[UpdateUserID]
		  ,[Notes]
		  ,[OrderSourceId]
		  ,[SourceId]
		  ,[OrderStatusId]
		  ,[CustomerId]
		  ,[OrderOverallStatusId]
		)

	SELECT 			
	    CASE 
			WHEN CHARINDEX('-', [OrderNumber]) = 0
				THEN CONCAT (TRIM([OrderNumber]),'-1')
			ELSE CONCAT (SUBSTRING([OrderNumber], 1, CHARINDEX('-', [OrderNumber]))
					,@CntOfOrders + 1)
		END
      ,[WorkPlanOpenDate]
      ,[IsCancelled]
      ,SYSUTCDATETIME()
      ,[UpdatedDate]
      ,@LoggedInUserId
      ,@LoggedInUserId
      ,[Notes]
      ,[OrderSourceId]
      ,[SourceId]
      ,[OrderStatusId]
      ,[CustomerId]
      ,[OrderOverallStatusId]
	FROM [dbo].[OrderWorkPlans]
	WHERE OrderWorkPlanId = @OrderId

	SELECT @NewOrderWorkPlanId = SCOPE_IDENTITY()

	UPDATE od
		SET OrderWorkPlanId = @NewOrderWorkPlanId
	FROM [dbo].[OrderDetails] as od
	WHERE od.OrderWorkPlanId = @OrderId
		AND od.OrderDetailId NOT IN
		(
		SELECT OrderDetailsId FROM #OrderDetailsIds
		)
COMMIT
END TRY

BEGIN CATCH
	ROLLBACK
END CATCH

END
GO
