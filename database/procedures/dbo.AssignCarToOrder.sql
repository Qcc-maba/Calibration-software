-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- =============================================
-- Proc:        dbo.AssignCarToOrder
-- Jira:        MBA-160 "Create SP to save the car placement"
--              (parent MBA-91 "Assign car to the order")
--              Originally authored under MABA-182 (Eduard Kudlaiev, 17/03/2025);
--              re-published here as the reviewable source of truth for MBA-160.
-- Description: Upsert (INSERT/UPDATE) that saves a car placement for one order on one
--              calendar day. The day is split into 4 quarters (0..3 = 9:00 / 11:00 /
--              14:00 / 16:00). The set of quarters passed in @QuartersOfDay is merged
--              onto the existing CarsToOrder row for (CarId, OrderWorkPlanId, AssignDate)
--              if one exists, otherwise a new row is inserted. As a side effect it also
--              back-fills the CarId/AssigmentDate onto the order's placeholder device- and
--              calibrator-to-workplan rows so the assignment date propagates through.
--
-- Inputs:
--   @CarID             INT            -- dbo.Cars.CarId to place
--   @OrderNumber       NCHAR(12)      -- resolves to OrderWorkPlans.OrderWorkPlanId (active only)
--   @Date              DATE           -- assignment (placement) date
--   @QuartersOfDay     NVARCHAR(10)   -- CSV of quarter ids, e.g. '0,1,2,3'
--   @LoggedInUserEmail NVARCHAR(100)  -- resolves to UserId via dbo.GetSourceFilterByEmail
--
-- Output:      None (no result set). Writes to dbo.CarsToOrder and back-fills
--              dbo.MeasurementDevicesToOrderHeaders and dbo.CalibratorsToWorkPlan.
--
-- Called from: app tRPC cars.assignCarToOrder
--              (src/server/api/routers/cars/cars.ts):
--              exec dbo.AssignCarToOrder @CarID, @OrderNumber, @Date, @QuartersOfDay, @LoggedInUserEmail
--
-- NOTES FOR REVIEW:
--   1. Errors reach the caller (MBA-862, MBA-1046). The original CATCH rolled back and
--      returned nothing, so a failed save came back to the app as success and the
--      coordinator saw the assignment vanish with no error (MBA-1046). The CATCH now
--      rolls back and re-THROWs. SET XACT_ABORT ON makes any error inside the
--      transaction doom it, so no statement after a failed one can commit. The
--      re-THROW was committed in August (37e87a5) but never reached STAGE: on
--      2026-12-03 STAGE still had the silent CATCH (modify_date 2026-08-31 09:10).
--   2. The quarter guard `SUM(QuarterId) > 6` is only a coarse sanity check (0+1+2+3 = 6),
--      so it never rejects a legitimate full-day selection but also does not validate that
--      values are strictly within {0,1,2,3}. Preserved from the original for the default mode;
--      @ReplaceQuarters = 1 validates the list strictly (note 3).
--   3. Time slots. By default (@ReplaceQuarters = 0) an existing car-day keeps its slots and
--      gains the ones passed: COALESCE(new, existing), so a slot can never be cleared. To
--      drop one, the edit dialogs removed the whole day (dbo.RemoveCarAssignment) and wrote
--      it again, which sent the calibrators a false "You've been unassigned" notification on
--      every such edit and risked the day if the second call failed.
--      MBA-1046 (Dako, Jira 38627): @ReplaceQuarters = 1 makes @QuartersOfDay the car-day's
--      exact set - slots not passed are cleared - so a same-car, same-day edit is one call.
--      An empty set, or a slot outside 0..3, is refused then (51000): removing the day is
--      RemoveCarAssignment's job. Optional and last, so existing callers keep the merge.
--      A slot change is silent in both modes: nobody on the car-day is notified (adding
--      slots never notified either). Announcing changed hours would be a new notification.
--   4. MBA-1046: the order's equipment and calibrators follow the car. Rows on no car are
--      adopted (they have no date since 2026-12-15; older ones carried one), and a car-day with
--      nobody on it copies from the order's earliest day on any car when this car has none.
--      Only live rows are read or moved. See the comment above the back-fill.
--   5. MBA-1046 (2026-12-15, PR #136): a car-day this call CREATES takes the crew in (adopt and
--      copy below). An EXISTING car-day keeps exactly who is on it, including nobody - a car-day
--      emptied on purpose is kept (decision 39001) and no later call may refill it, whether an
--      hours edit or a slot ticked in the scheduling grid - unless the caller says it is a move:
--      @CarryCrew = 1, sent only by the app's car / day edit (this call on the target, then
--      dbo.RemoveCarAssignment on the source), so a move onto a car-day the order already has
--      still carries its crew. A plain assign cannot be told apart from a move, hence the flag.
--      Optional and last; without it existing car-days are never back-filled.
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[AssignCarToOrder]
@CarID INT,
@OrderNumber NCHAR(12),
@Date DATE,
@QuartersOfDay NVARCHAR(10),
@LoggedInUserEmail NVARCHAR(100) = NULL,
@ReplaceQuarters BIT = 0,  -- MBA-1046: 1 = @QuartersOfDay is the car-day's exact set (note 3)
@CarryCrew BIT = 0         -- MBA-1046: 1 = a move; an existing car-day takes the crew in too (note 5)
--EXEC dbo.AssignCarToOrder @CarID = 3,@OrderNumber = 'LA25101669',@Date = '2025-04-11',@QuartersOfDay ='0,1,2,3'

AS
BEGIN
SET XACT_ABORT ON;

DECLARE @LoggedInUserId INT
DECLARE @SourceId TINYINT

SELECT
 @LoggedInUserId  = d.UserId
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

DROP TABLE IF EXISTS #QuartersOfDay
CREATE TABLE #QuartersOfDay
(
QuarterId INT
)

INSERT #QuartersOfDay(QuarterId)
SELECT Value FROM dbo.ParseCSVToTable(@QuartersOfDay)

if (SELECT SUM(QuarterId) FROM #QuartersOfDay) > 6
THROW 51000, 'Incorrect values passed for quaters.', 1;

/* Replace mode clears every slot not named, so a bad list must not get through: '' parses as one
   row read as slot 0, and a value outside 0..3 (e.g. '1,5') passes the SUM guard above. */
IF @ReplaceQuarters = 1 AND (NULLIF(LTRIM(RTRIM(@QuartersOfDay)), N'') IS NULL
                             OR NOT EXISTS (SELECT 1 FROM #QuartersOfDay WHERE QuarterId BETWEEN 0 AND 3))
THROW 51000, 'At least one time slot is required when replacing the time slots.', 1;

/* Checked on the raw list as well: dbo.ParseCSVToTable returns an empty piece for '1,,3', '1,3,'
   or ',1', and an empty piece becomes slot 0. Spaces are allowed; anything else but 0-3 and
   single commas between them is refused. */
DECLARE @SlotList NVARCHAR(10) = REPLACE(@QuartersOfDay, N' ', N'')
IF @ReplaceQuarters = 1 AND (EXISTS (SELECT 1 FROM #QuartersOfDay WHERE QuarterId IS NULL OR QuarterId NOT BETWEEN 0 AND 3)
                             OR @SlotList LIKE N'%[^0-3,]%' OR @SlotList LIKE N'%,,%'
                             OR @SlotList LIKE N',%' OR @SlotList LIKE N'%,')
THROW 51000, 'Time slots must be 0 to 3 when replacing the time slots.', 1;

DECLARE @OrderWorkPlanId INT
SELECT @OrderWorkPlanId =  o.OrderWorkPlanId FROM [dbo].[OrderWorkPlans] as o
WHERE o.OrderNumber = @OrderNumber AND o.IsCancelled = 0
IF @OrderWorkPlanId IS NULL
THROW 51000, 'Incorrect or not active order number passed.', 1;

if NOT EXISTS (
SELECT 1 FROM dbo.Cars as c
WHERE c.CarId = @CarID
)
THROW 51000, 'Incorrect car id passed.', 1;

DECLARE
@part0db BIT,
@part1db BIT,
@part2db BIT,
@part3db BIT,
@exists BIT

SELECT
    @part0db = MAX(CASE WHEN QuarterId = 0 THEN 1 ELSE NULL END),
    @part1db = MAX(CASE WHEN QuarterId = 1 THEN 1 ELSE NULL END),
    @part2db = MAX(CASE WHEN QuarterId = 2 THEN 1 ELSE NULL END),
    @part3db = MAX(CASE WHEN QuarterId = 3 THEN 1 ELSE NULL END)
FROM #QuartersOfDay;

BEGIN TRY
	BEGIN TRAN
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

		/* Read the car-day under the lock (PR #91 re-check): read before it, two calls for a car-day
		   that did not exist yet both saw none, and the second inserted a duplicate CarsToOrder row
		   after waiting - e.g. a client retry overlapping an aborted call still running here.
		   With @ReplaceQuarters = 1 the existing slots are not merged in (note 3). */
		SELECT  @part0db =  IIF(@ReplaceQuarters = 1, @part0db, COALESCE(@part0db,AssignQuater0)),
				@part1db =  IIF(@ReplaceQuarters = 1, @part1db, COALESCE(@part1db,AssignQuater1)),
				@part2db =  IIF(@ReplaceQuarters = 1, @part2db, COALESCE(@part2db,AssignQuater2)),
				@part3db =  IIF(@ReplaceQuarters = 1, @part3db, COALESCE(@part3db,AssignQuater3)),
				@exists = 1
		FROM [dbo].[CarsToOrder] as cto
		WHERE cto.CarId = @CarID AND cto.OrderWorkPlanId = @OrderWorkPlanId
				AND cto.AssignDate = @Date AND cto.IsDeleted = 0

		/* MBA-1046 (2026-12-15, note 5): only a car-day created here, or a move (@CarryCrew = 1),
		   takes the crew in. An existing car-day otherwise keeps exactly who is on it, including
		   nobody: a coordinator who emptied it (dbo.AssignCalibratorsToOrder rule 5 keeps it now)
		   must not see the removed people come back on an hours edit or a slot ticked in the grid
		   (PR #136 review, round 2). */
		DECLARE @ShouldBackFill BIT = IIF(@exists IS NULL OR @CarryCrew = 1, 1, 0)

		IF @exists IS NULL

		INSERT [dbo].[CarsToOrder](CarId,OrderWorkPlanId,AssignDate,AssignQuater0,AssignQuater1,AssignQuater2,AssignQuater3,UpdateUserID)
		SELECT @CarID as CarID,
			   @OrderWorkPlanId as OrderWorkPlanId,
			   @Date as AssignDate,
			   @part0db as AssignQuater0,
			   @part1db as AssignQuater1,
			   @part2db as AssignQuater2,
			   @part3db as AssignQuater3,
			   @LoggedInUserId


		ELSE

		UPDATE [dbo].[CarsToOrder]
		SET AssignQuater0 = @part0db,
			AssignQuater1 = @part1db,
			AssignQuater2 = @part2db,
			AssignQuater3 = @part3db,
			UpdatedDate = SYSUTCDATETIME(),
			UpdateUserID = @LoggedInUserId
		WHERE CarId = @CarID AND OrderWorkPlanId = @OrderWorkPlanId
				AND AssignDate = @Date AND IsDeleted = 0

		IF @ShouldBackFill = 1
		BEGIN
		/* MBA-1046: bring the order's equipment and calibrators onto this car-day.
		   1. Adopt the rows that are on no car yet, whatever their date: since 2026-12-15 a no-car
		      row has none, but older ones carried the order's start date, so the old test "CarId
		      and AssigmentDate both NULL" never matched them. A no-car row means "on the
		      order, not on a car yet" (MBA-1046 decision, CS PR #91). One row per person or device
		      is adopted; their other no-car rows are dropped once they are on this car-day.
		   2. If nothing is on this car-day after that, copy the set of the order's earliest
		      day on this car, as before; failing that, the earliest day on any car. The second
		      source is new: an order moved to a car it never used came out with no calibrator,
		      and so was missing from the work diary. Rows on another car on the SAME day are
		      never a source, and no calibrator or device already on another car that day is
		      moved or copied, because each rides one car a day. */
		;WITH nocar AS (
			SELECT md.*, ROW_NUMBER() OVER (PARTITION BY md.MeasurementDeviceId ORDER BY md.MeasurementDevicesToOrderHeadersId) AS rn
			FROM [dbo].[MeasurementDevicesToOrderHeaders] as md
			WHERE md.OrderWorkPlanId = @OrderWorkPlanId AND md.CarId IS NULL AND md.IsDeleted = 0)
		UPDATE nocar
		SET CarId = @CarID,
			AssigmentDate = @Date
		WHERE rn = 1
			AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] as x
			                WHERE x.OrderWorkPlanId = @OrderWorkPlanId AND x.CarId = @CarID AND x.AssigmentDate = @Date
			                  AND x.IsDeleted = 0 AND x.MeasurementDeviceId = nocar.MeasurementDeviceId)
			AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] as busy
			                WHERE busy.MeasurementDeviceId = nocar.MeasurementDeviceId AND busy.AssigmentDate = @Date
			                  AND busy.CarId <> @CarID AND busy.IsDeleted = 0)

		/* A device now on this car-day needs no order-level row any more: drop its other no-car rows. */
		UPDATE md
		SET IsDeleted = 1,
			UpdatedDate = SYSUTCDATETIME(),
			UpdateUserID = @LoggedInUserId
		FROM [dbo].[MeasurementDevicesToOrderHeaders] as md
		WHERE md.OrderWorkPlanId = @OrderWorkPlanId AND md.CarId IS NULL AND md.IsDeleted = 0
			AND EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] as x
			            WHERE x.OrderWorkPlanId = @OrderWorkPlanId AND x.CarId = @CarID AND x.AssigmentDate = @Date
			              AND x.IsDeleted = 0 AND x.MeasurementDeviceId = md.MeasurementDeviceId)

		IF NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarID AND AssigmentDate = @Date AND IsDeleted = 0)
			INSERT INTO [dbo].[MeasurementDevicesToOrderHeaders]
					   ([OrderWorkPlanId]
					   ,[MeasurementDeviceId]
					   ,[CreatedByUserId]
					   ,[AssigmentDate]
					   ,[CarId])

			SELECT TOP 1 WITH TIES
					@OrderWorkPlanId,
					src.[MeasurementDeviceId],
					@LoggedInUserId,
					@Date,
					@CarID
			FROM [dbo].[MeasurementDevicesToOrderHeaders] as src
			WHERE src.OrderWorkPlanId = @OrderWorkPlanId AND src.CarId IS NOT NULL AND src.IsDeleted = 0
				AND NOT (src.AssigmentDate = @Date AND src.CarId <> @CarID)
				/* nor a device already riding another car that day, on any order */
				AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDevicesToOrderHeaders] as busy
				                WHERE busy.MeasurementDeviceId = src.MeasurementDeviceId AND busy.AssigmentDate = @Date
				                  AND busy.CarId <> @CarID AND busy.IsDeleted = 0)
			ORDER BY IIF(src.CarId = @CarID, 0, 1), src.AssigmentDate, src.CarId

		;WITH nocar AS (
			SELECT cal.*, ROW_NUMBER() OVER (PARTITION BY cal.CalibratorId ORDER BY cal.CalibratorsToWorkPlanId) AS rn
			FROM [dbo].[CalibratorsToWorkPlan] as cal
			WHERE cal.OrderWorkPlanId = @OrderWorkPlanId AND cal.CarId IS NULL AND cal.IsDeleted = 0)
		UPDATE nocar
		SET CarId = @CarID,
			AssigmentDate = @Date
		WHERE rn = 1
			AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as x
			                WHERE x.OrderWorkPlanId = @OrderWorkPlanId AND x.CarId = @CarID AND x.AssigmentDate = @Date
			                  AND x.IsDeleted = 0 AND x.CalibratorId = nocar.CalibratorId)
			AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as busy
			                WHERE busy.CalibratorId = nocar.CalibratorId AND busy.AssigmentDate = @Date
			                  AND busy.CarId <> @CarID AND busy.IsDeleted = 0)

		/* A calibrator now on this car-day needs no order-level row any more: drop the other no-car rows. */
		UPDATE cal
		SET IsDeleted = 1,
			UpdatedDate = SYSUTCDATETIME(),
			UpdateUserID = @LoggedInUserId
		FROM [dbo].[CalibratorsToWorkPlan] as cal
		WHERE cal.OrderWorkPlanId = @OrderWorkPlanId AND cal.CarId IS NULL AND cal.IsDeleted = 0
			AND EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as x
			            WHERE x.OrderWorkPlanId = @OrderWorkPlanId AND x.CarId = @CarID AND x.AssigmentDate = @Date
			              AND x.IsDeleted = 0 AND x.CalibratorId = cal.CalibratorId)

		IF NOT EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] WHERE OrderWorkPlanId = @OrderWorkPlanId AND CarId = @CarID AND AssigmentDate = @Date AND IsDeleted = 0)
			INSERT INTO [dbo].[CalibratorsToWorkPlan]
					   ([OrderWorkPlanId]
					   ,[CalibratorId]
					   ,[UpdateUserID]
					   ,[AssigmentDate]
					   ,[CarId])

			SELECT TOP 1 WITH TIES
					@OrderWorkPlanId,
					src.[CalibratorId],
					@LoggedInUserId,
					@Date,
					@CarID
			FROM [dbo].[CalibratorsToWorkPlan] as src
			WHERE src.OrderWorkPlanId = @OrderWorkPlanId AND src.CarId IS NOT NULL AND src.IsDeleted = 0
				AND NOT (src.AssigmentDate = @Date AND src.CarId <> @CarID)
				/* nor anyone already riding another car that day, on any order */
				AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as busy
				                WHERE busy.CalibratorId = src.CalibratorId AND busy.AssigmentDate = @Date
				                  AND busy.CarId <> @CarID AND busy.IsDeleted = 0)
			ORDER BY IIF(src.CarId = @CarID, 0, 1), src.AssigmentDate, src.CarId
		END

	COMMIT
END TRY

BEGIN CATCH
	IF @@TRANCOUNT > 0 ROLLBACK;
	THROW;
END CATCH

/*
UPDATE [dbo].[OrderWorkPlans]
SET AssigmentDate = @Date
WHERE OrderNumber = @OrderNumber
*/

END
