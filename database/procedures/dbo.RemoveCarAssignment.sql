-- =============================================
-- Proc:        dbo.RemoveCarAssignment
-- Jira:        MABA-567 (Eduard Kudlaiev, 21/01/2026): cancel the car, calibrator and
--              equipment assignment of one order on one day.
--              MBA-1046: first checked into the repo, from the STAGE definition of
--              2026-08-31 09:10, with the changes below.
-- Why the changes (MBA-1046):
--   1. Errors. The three soft-delete UPDATEs and the notification INSERT ran in a bare
--      BEGIN TRANSACTION / COMMIT with no TRY/CATCH and no XACT_ABORT. A failing statement
--      in SQL Server ends only that statement: the rest still ran and COMMIT kept a
--      half-done removal (on the local STAGE copy: calibrator unassigned, car still
--      assigned), while the app was told the call failed. The app's edit dialog (app
--      PR #235) undoes a failed edit on the assumption that a failed call changed nothing.
--      Now any error rolls the whole removal back and is re-thrown to the caller.
--   2. Only live rows. The UPDATEs and the notification list had no IsDeleted filter, so
--      every removal re-stamped rows deleted earlier and re-notified their calibrators.
--      The local STAGE copy holds 13 repeated "You've been unassigned" notifications.
--   3. Notify whom was removed. The list was read before the transaction and could differ
--      from the rows the UPDATE changed; it now comes from the UPDATE's OUTPUT.
--
-- Side effects worth knowing (unchanged, see MBA-1046):
--   - The calibrator and equipment rows of that order, car and day are soft-deleted too.
--     dbo.AssignCarToOrder on the same car and day afterwards restores the car, but
--     restores calibrators and equipment only by copying them from another active day of
--     the same order on the same car. For a one-day order nothing is copied back.
--   - Every calibrator removed gets a "You've been unassigned" notification, including
--     when the app removes a day only to write it again.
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

	DECLARE @NotificationText NVARCHAR(200)
	SELECT @NotificationText = CONCAT('You''ve been unassigned from order #',wp.OrderNumber,' for ',@AssigmentDate)
	FROM [dbo].[OrderWorkPlans] as wp
	WHERE wp.OrderWorkPlanId = @OrderWorkPlanId

	DECLARE @Removed TABLE
	(
	CalibratorId INT
	)

	BEGIN TRY
		BEGIN TRANSACTION

			UPDATE [dbo].[CalibratorsToWorkPlan]
			SET IsDeleted = 1,
			    UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			OUTPUT inserted.CalibratorId INTO @Removed(CalibratorId)
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssigmentDate = @AssigmentDate
				AND IsDeleted = 0

			UPDATE [dbo].[CarsToOrder]
			SET IsDeleted = 1,
				UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssignDate = @AssigmentDate
				AND IsDeleted = 0

			UPDATE [dbo].[MeasurementDevicesToOrderHeaders]
			SET IsDeleted = 1,
				UpdatedDate = GETDATE(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssigmentDate = @AssigmentDate
				AND IsDeleted = 0

			INSERT INTO [dbo].[CalibratorNotifications]
					([CalibratorId]
					,[OrderWorkPlanId]
					,[NotificationText]
					,[CreatedDate]
					,[CreateUserId]
					,[IsDeleted]
					,[NotificationTypeId])
			SELECT
					r.CalibratorId
					,@OrderWorkPlanId
					,@NotificationText
					,GETDATE()
					,@LoggedInUserId
					,0
					,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG='CancelOrderNotification')
			FROM @Removed as r

		COMMIT
	END TRY
	BEGIN CATCH
		IF @@TRANCOUNT > 0 ROLLBACK;
		THROW;
	END CATCH

END
