-- =============================================
-- Proc:        dbo.RemoveCarAssignment
-- Jira:        MABA-567 (Eduard Kudlaiev, 21/01/2026): cancel the car, calibrator and
--              equipment assignment of one order on one day.
--              MBA-1046: first checked into the repo, from the STAGE definition of
--              2026-08-31 09:10, with error handling added.
-- Why the change:
--              The three soft-delete UPDATEs and the notification INSERT ran in a bare
--              BEGIN TRANSACTION / COMMIT with no TRY/CATCH and no XACT_ABORT. A failing
--              statement in SQL Server ends only that statement: the rest still ran and
--              COMMIT kept a half-done removal (for example the car gone but the calibrator
--              still assigned), while the app was told the call failed. The app's edit
--              dialog (app PR #235) undoes a failed edit on the assumption that a failed
--              call changed nothing, so a partial commit is exactly the case it cannot fix.
--              Now any error rolls the whole removal back and is re-thrown to the caller.
--              The body is otherwise unchanged.
--
-- Side effects worth knowing (unchanged, see MBA-1046):
--   - The calibrator and equipment rows of that order, car and day are soft-deleted too.
--     dbo.AssignCarToOrder on the same car and day afterwards restores the car, but
--     restores calibrators and equipment only by copying them from another active day of
--     the same order on the same car. For a one-day order nothing is copied back.
--   - Every calibrator on the removed rows gets a "You've been unassigned" notification,
--     including when the app removes a day only to write it again.
--
-- Called from: app tRPC cars.unassignCarFromOrder (src/server/api/routers/cars/cars.ts)
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[RemoveCarAssignment]
@OrderWorkPlanId INT,
@AssigmentDate DATE,
@CarId INT,
@LoggedInUserEmail NVARCHAR(100)
AS
BEGIN
	SET NOCOUNT ON;
	SET XACT_ABORT ON;

	DECLARE @LoggedInUserId INT
	DECLARE @SourceId TINYINT

	SELECT
	 @LoggedInUserId  = d.UserId
	,@SourceId = d.SourceId
	FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d


	DECLARE @Notification TABLE
	(
	CalibratorId INT,
	NotificationText NVARCHAR(200)
	)
	INSERT @Notification(CalibratorId,NotificationText)
	SELECT ca.CalibratorId, CONCAT('You''ve been unassigned from order #',wp.OrderNumber,' for ',@AssigmentDate)
	FROM [dbo].[CalibratorsToWorkPlan] as ca
	JOIN [dbo].[OrderWorkPlans] as wp ON ca.OrderWorkPlanId = wp.OrderWorkPlanId
	WHERE ca.OrderWorkPlanId = @OrderWorkPlanId AND ca.CarId = @CarId AND ca.AssigmentDate = @AssigmentDate

	BEGIN TRY
		BEGIN TRANSACTION

			UPDATE [dbo].[CalibratorsToWorkPlan]
			SET IsDeleted = 1,
			    UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssigmentDate = @AssigmentDate

			UPDATE [dbo].[CarsToOrder]
			SET IsDeleted = 1,
				UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssignDate = @AssigmentDate

			UPDATE [dbo].[MeasurementDevicesToOrderHeaders]
			SET IsDeleted = 1,
				UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssigmentDate = @AssigmentDate

			INSERT INTO [dbo].[CalibratorNotifications]
					([CalibratorId]
					,[OrderWorkPlanId]
					,[NotificationText]
					,[CreatedDate]
					,[CreateUserId]
					,[IsDeleted]
					,[NotificationTypeId])
			SELECT
					c.CalibratorID
					,@OrderWorkPlanId
					,c.[NotificationText]
					,GETDATE()
					,@LoggedInUserId
					,0
					,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG='CancelOrderNotification')
			FROM @Notification as c

		COMMIT
	END TRY
	BEGIN CATCH
		IF @@TRANCOUNT > 0 ROLLBACK;
		THROW;
	END CATCH

END
