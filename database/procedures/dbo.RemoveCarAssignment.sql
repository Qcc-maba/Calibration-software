-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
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
--   4. A person's last row on the order goes back on no car instead of being deleted (PR #91).
--   5. ...and with no date (2026-12-15, Eyal's retest, Jira 38953 / decision 39001). A row on no
--      car is "on the order, not on a car yet" and has no day; the old date kept the person
--      busy on a day their order no longer had a car (the calibrators dialog, GetAllCalibrators,
--      the customer's upcoming date and the approval e-mail all read it).
--
-- Side effects worth knowing (unchanged, see MBA-1046):
--   - The calibrator and equipment rows of that order, car and day leave the day too: deleted
--     when the person or device has another live row on the order, otherwise put back on no
--     car (change 4), where the next dbo.AssignCarToOrder adopts them.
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

	/* MBA-1046 (CS PR #91): a calibrator or device whose LAST live row on the order is on this
	   car-day is not deleted but put back on no car: removing a car takes them off that day, not
	   off the order. dbo.AssignCarToOrder adopts a no-car row onto the next car-day, so a removal
	   followed by a new car (app PR #235's edit) brings them back. Of several rows of one person
	   on this car-day, only the first is kept. Every row taken off the day is notified, as before. */
	DECLARE @Plan TABLE (Id INT PRIMARY KEY, Keep BIT);

	BEGIN TRY
		BEGIN TRANSACTION
			/* MBA-1046 (CS PR #91): one writer at a time per order. The calibrators dialog fires one call
			per car and date at once (Promise.all), and AssignCarToOrder / RemoveCarAssignment /
			AssignCalibratorsToOrder all decide "does this person already have a live row?" before they
			write; two concurrent calls could both answer no and both insert. The lock is released at
			COMMIT or ROLLBACK. */
			DECLARE @OrderLock NVARCHAR(255) = CONCAT(N'MBA1046.OrderAssignment.', @OrderWorkPlanId);
			DECLARE @OrderLockResult INT;
			EXEC @OrderLockResult = sys.sp_getapplock @Resource = @OrderLock, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 30000;
			IF @OrderLockResult < 0
			    THROW 51046, 'Another change to this order''s assignments is still running; try again.', 1;


			INSERT @Plan (Id, Keep)
			SELECT ca.CalibratorsToWorkPlanId,
			       IIF(ROW_NUMBER() OVER (PARTITION BY ca.CalibratorId ORDER BY ca.CalibratorsToWorkPlanId) = 1
			           AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as other
			                           WHERE other.OrderWorkPlanId = @OrderWorkPlanId AND other.CalibratorId = ca.CalibratorId
			                             AND other.IsDeleted = 0
			                             AND (other.CarId IS NULL OR other.CarId <> @CarId OR other.AssigmentDate <> @AssigmentDate)), 1, 0)
			FROM [dbo].[CalibratorsToWorkPlan] as ca
			WHERE ca.OrderWorkPlanId = @OrderWorkPlanId AND ca.CarId = @CarId AND ca.AssigmentDate = @AssigmentDate
				AND ca.IsDeleted = 0

			UPDATE ca
			SET IsDeleted = IIF(p.Keep = 1, 0, 1),
				CarId = IIF(p.Keep = 1, NULL, ca.CarId),
				AssigmentDate = IIF(p.Keep = 1, NULL, ca.AssigmentDate),
			    UpdatedDate = SYSUTCDATETIME(),
				UpdateUserID = @LoggedInUserId
			OUTPUT inserted.CalibratorId INTO @Removed(CalibratorId)
			FROM [dbo].[CalibratorsToWorkPlan] as ca
			JOIN @Plan as p ON p.Id = ca.CalibratorsToWorkPlanId

			UPDATE [dbo].[CarsToOrder]
			SET IsDeleted = 1,
				UpdatedDate = SYSUTCDATETIME(),
				UpdateUserID = @LoggedInUserId
			WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarId AND AssignDate = @AssigmentDate
				AND IsDeleted = 0

			DELETE @Plan

			INSERT @Plan (Id, Keep)
			SELECT md.MeasurementDevicesToOrderHeadersId,
			       IIF(ROW_NUMBER() OVER (PARTITION BY md.MeasurementDeviceId ORDER BY md.MeasurementDevicesToOrderHeadersId) = 1
			           AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] as other
			                           WHERE other.OrderWorkPlanId = @OrderWorkPlanId AND other.MeasurementDeviceId = md.MeasurementDeviceId
			                             AND other.IsDeleted = 0
			                             AND (other.CarId IS NULL OR other.CarId <> @CarId OR other.AssigmentDate <> @AssigmentDate)), 1, 0)
			FROM [dbo].[MeasurementDevicesToOrderHeaders] as md
			WHERE md.OrderWorkPlanId = @OrderWorkPlanId AND md.CarId = @CarId AND md.AssigmentDate = @AssigmentDate
				AND md.IsDeleted = 0

			UPDATE md
			SET IsDeleted = IIF(p.Keep = 1, 0, 1),
				CarId = IIF(p.Keep = 1, NULL, md.CarId),
				AssigmentDate = IIF(p.Keep = 1, NULL, md.AssigmentDate),
				UpdatedDate = SYSUTCDATETIME(),
				UpdateUserID = @LoggedInUserId
			FROM [dbo].[MeasurementDevicesToOrderHeaders] as md
			JOIN @Plan as p ON p.Id = md.MeasurementDevicesToOrderHeadersId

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
					,SYSUTCDATETIME()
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
