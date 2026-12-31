-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 17/09/2025
-- Description:	This SP should set order status. It should take an array of order IDs and return the status of the operation.
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-176
--
-- MBA-926 (2026-12-10): first committed copy, taken verbatim from STAGE, plus one rule.
--   An order at 75 Finished is closed: the packer, driver or external calibrator set it
--   and it has left every working screen for the calibration history. This procedure no longer
--   moves an order OUT of Finished - @OrderStatus with any other status throws 51260 and writes
--   nothing, for every order in the list. Reopening is its own deliberate action,
--   dbo.ReopenOrder, so a screen that re-sends an older status (the packing screen sets
--   AwaitingCollection before the collector signs) cannot reopen a closed order as a side effect.
--   Setting Finished again, @Canceled and @ClientConfirmationStatus are unchanged.
--   51267 if no OrderStatus is named Finished, so a renamed status fails loudly instead of
--   switching the guard off.
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[SetOrderStatus]
@OrderIDs NVARCHAR(2000),
@Canceled BIT = NULL,
@OrderStatus INT = NULL,
@ClientConfirmationStatus INT = NULL
--EXEC dbo.SetOrderStatus @OrderIDs = N'LA24101259,LA24101282,LA24101290,LA24101296,LA24101306,LA24101328'

AS
BEGIN

SET NOCOUNT ON;

DECLARE @SpecifiedCount INT
SET @SpecifiedCount =
          (CASE WHEN @Canceled IS NOT NULL THEN 1 ELSE 0 END)
        + (CASE WHEN @OrderStatus IS NOT NULL THEN 1 ELSE 0 END)
        + (CASE WHEN @ClientConfirmationStatus IS NOT NULL THEN 1 ELSE 0 END);

IF @SpecifiedCount > 1 OR @SpecifiedCount = 0
THROW 51000, 'Only one parameter should be specified: @Canceled or @OrderStatus or @ClientConfirmationStatus.', 1;


DROP TABLE IF EXISTS #OrderIDs
CREATE TABLE #OrderIDs
(
OrderNumber NVARCHAR(20) COLLATE Latin1_General_100_CI_AI_SC
)

INSERT #OrderIDs(OrderNumber)
SELECT Value FROM dbo.ParseCSVToTable(@OrderIDs)

/* MBA-926: a Finished order is not reopened here - see the header. Checked before any write, so
   a list that holds one closed order changes none of them. */
IF @OrderStatus IS NOT NULL
BEGIN
    DECLARE @FinishedStatusId INT =
        (SELECT s.StatusId
         FROM [dbo].[Statuses] AS s
         JOIN [dbo].[StatusesCategories] AS sc ON sc.StatusCategoryId = s.StatusCategoryId
         WHERE sc.StatusDescriptionENG = N'OrderStatus' AND s.StatusDescriptionENG = N'Finished');

    /* A renamed status would make every comparison below UNKNOWN and skip the guard silently -
       the way 'Executed' went stale in the list procedures. */
    IF @FinishedStatusId IS NULL
        THROW 51267, 'SetOrderStatus: no OrderStatus named Finished in dbo.Statuses.', 1;

    IF @OrderStatus <> @FinishedStatusId
    BEGIN
        DECLARE @ClosedOrders NVARCHAR(1000) =
            (SELECT STRING_AGG(CAST(LTRIM(RTRIM(o.OrderNumber)) AS NVARCHAR(MAX)), N', ')
             FROM [dbo].[OrderWorkPlans] AS o
             JOIN #OrderIDs AS upd ON o.OrderNumber = upd.OrderNumber
             WHERE o.OrderOverallStatusId = @FinishedStatusId);

        IF @ClosedOrders IS NOT NULL
        BEGIN
            DECLARE @ClosedMsg NVARCHAR(2048) =
                CONCAT(N'Order(s) ', @ClosedOrders, N' are finished and cannot change status. Reopen them with dbo.ReopenOrder first.');
            THROW 51260, @ClosedMsg, 1;
        END
    END
END

IF @Canceled IS NOT NULL
BEGIN

    UPDATE o
    SET o.IsCancelled = 1
    FROM [dbo].[OrderWorkPlans] as o
    JOIN #OrderIDs as upd ON o.OrderNumber = upd.OrderNumber

    INSERT INTO [dbo].[CalibratorNotifications]
           ([CalibratorId]
           ,[OrderWorkPlanId]
           ,[NotificationText]
           ,[CreatedDate]
           ,[CreateUserId]
           ,[IsDeleted]
           ,[NotificationTypeId])
    SELECT
            cwp.CalibratorID
           ,o.OrderWorkPlanId
           ,CONCAT('Order ',LTRIM(RTRIM(o.OrderNumber)),' was cancelled.') AS [NotificationText]
           ,SYSUTCDATETIME()
           ,0
           ,0
           ,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG='CancelOrderNotification')
    FROM [dbo].[OrderWorkPlans] as o
    JOIN #OrderIDs as upd ON o.OrderNumber = upd.OrderNumber
    JOIN [dbo].[CalibratorsToWorkPlan] as cwp ON o.OrderWorkPlanId = cwp.OrderWorkPlanId

END

IF @OrderStatus IS NOT NULL
UPDATE o
SET o.OrderOverallStatusId = @OrderStatus
FROM [dbo].[OrderWorkPlans] as o
JOIN #OrderIDs as upd ON o.OrderNumber = upd.OrderNumber
/* MBA-926: re-checked in the write, so an order another session finished after the check above
   is left alone rather than moved out of Finished (review of PR #119). */
WHERE @OrderStatus = @FinishedStatusId
   OR o.OrderOverallStatusId IS NULL
   OR o.OrderOverallStatusId <> @FinishedStatusId

IF @ClientConfirmationStatus IS NOT NULL
UPDATE o
SET o.ClientConfirmationStatusId = @ClientConfirmationStatus
FROM [dbo].[OrderWorkPlans] as o
JOIN #OrderIDs as upd ON o.OrderNumber = upd.OrderNumber

IF EXISTS (SELECT 1 FROM [dbo].[Statuses] WHERE StatusId = @ClientConfirmationStatus AND StatusDescriptionENG='Pending')

INSERT INTO [dbo].[CalibratorNotifications]
        ([CalibratorId]
        ,[OrderWorkPlanId]
        ,[NotificationText]
        ,[CreatedDate]
        ,[CreateUserId]
        ,[IsDeleted]
        ,[NotificationTypeId])
SELECT
        cwp.CalibratorID
        ,o.OrderWorkPlanId
        ,CONCAT('Order ',LTRIM(RTRIM(o.OrderNumber)),' was delayed.') AS [NotificationText]
        ,SYSUTCDATETIME()
        ,0
        ,0
        ,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG='DelayOrderNotification')
FROM [dbo].[OrderWorkPlans] as o
JOIN #OrderIDs as upd ON o.OrderNumber = upd.OrderNumber
JOIN [dbo].[CalibratorsToWorkPlan] as cwp ON o.OrderWorkPlanId = cwp.OrderWorkPlanId

END
GO
