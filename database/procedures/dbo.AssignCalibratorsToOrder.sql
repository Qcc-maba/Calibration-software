-- =============================================
-- Proc:        dbo.AssignCalibratorsToOrder
-- Jira:        MABA-180 (Eduard Kudlaiev, 17/03/2025): assign calibrators to an order.
--              MBA-156: an upsert version was written here (re-activate + notify only new rows)
--              but never deployed; STAGE still ran the MABA-180 insert-only body on 2026-12-03
--              (modify_date 2026-08-31 09:10).
--              MBA-1046 (CS PR #91): this version, answering MBA-156's open review question 2.
-- Called from: app tRPC orders.assignCalibrators (src/server/api/routers/orders/orders.ts), once
--              per car and date of the calibrators dialog, and once per date for the calibrators
--              chosen with no car. Same name and parameters as before.
--
-- The rule (MBA-1046 decision, 2026-12-03): a calibrator row with no car means "on the order,
-- not on a car yet". dbo.AssignCarToOrder moves it onto the first car-day, and
-- dbo.RemoveCarAssignment puts a calibrator's last row back on no car. So:
--   1. With no @CarId, a calibrator who already has ANY live row on the order is left alone.
--      Matching on the date as well (MABA-180 and MBA-156 both did) inserted a second no-car row
--      once the car had taken the first one onto its own day, and MBA-156's wildcard UPDATE would
--      also have rewritten the calibrator's rows on cars.
--   2. With a @CarId, the calibrator's live no-car row is moved onto that car and date instead of
--      inserting a second row next to it; failing that, a new row is inserted unless the
--      calibrator is already on that car (and date, when one is given).
--   3. Only live rows count. MABA-180 also matched soft-deleted rows, so a calibrator whose
--      car-day had been removed could never be put back on it.
--   4. Only calibrators actually added (moved or inserted) are notified "Order ... was assigned."
--      MABA-180 notified everyone in the list on every save (MBA-156 note 1).
--
-- MBA-1081: unticking a calibrator in the dialog and saving removed nothing, because every
-- version of this procedure only ever added. @ReplaceCalibrators = 1 makes the list an exact set
-- (decisions 2026-12-08, Jira MBA-1081 comment 38703). Optional and last, so a caller that does
-- not pass it keeps the add-only behaviour above unchanged. Same pattern as
-- AssignCarToOrder's @ReplaceQuarters (MBA-1046, CS #92).
--   5. With a @CarId, the list is that car-day's exact set. A calibrator live on the car-day but
--      not in the list leaves it. If that was their last live row on the order, the row goes
--      back to no car, as in dbo.RemoveCarAssignment; otherwise it is soft-deleted.
--      If this call took someone off the car-day and nobody is left on it, the car-day itself
--      is retired exactly as RemoveCarAssignment does (decision 2026-12-08, PR #103 review):
--      its CarsToOrder row is soft-deleted and its equipment rows go back to no car (a device's
--      last row on the order) or are soft-deleted. A car-day left alone by the call is never
--      retired, even when it already had nobody on it.
--   6. With no @CarId, the list is the order's exact set of NO-CAR calibrators, on any date. A
--      live no-car row whose calibrator is not in the list is soft-deleted. This is how a
--      calibrator leaves the order. Each call is its own transaction, so 5 and 6 together are
--      right only if the app sends the no-car call AFTER the car calls have all SUCCEEDED, once
--      per save, also when its list is empty, and skips it when any car call failed. Otherwise a
--      calibrator unticked entirely can be put back on no car after the no-car call (and stay
--      on the order), or one moved from no car to a car whose call failed loses their only row.
--   7. Only the people actually removed (5 or 6) get "You've been unassigned", from the
--      UPDATE's OUTPUT, as in RemoveCarAssignment, and not those who are still there: on a car
--      the same day (car call: moved to another car), or anywhere on the order (no-car call:
--      a legacy no-car row next to a car row). A save that removes nobody notifies nobody.
--      Someone unticked entirely is notified twice (car-day, then order): accepted.
--      A move between cars on one day is silent only when the NEW car's call runs first. If the
--      old car's call runs first and it was their last row, rule 5 puts them on no car and they
--      are notified; the new car's call then adopts the row (test 8 pins this). The procedure
--      cannot see the next call; the app avoids it by sending the calls for cars that gain
--      someone before those for cars that lose someone.
--   8. With the flag, an empty or NULL list means "nobody". A list holding anything but ids,
--      commas and spaces, or an empty piece, is refused (51000): every name not listed is
--      removed in this mode, so a garbled list must not get through. A car call needs a date.
--   9. With the flag, an inactive calibrator who is already live in the set being replaced is
--      accepted, so a car-day holding someone deactivated since can still be saved.
--
-- Validation:  THROWs 51000 if any listed id is missing or inactive in dbo.Users (rule 9 aside),
--              51001 if the order number does not exist (from MBA-156),
--              51000 for a bad list or a car call with no date under @ReplaceCalibrators = 1.
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[AssignCalibratorsToOrder]
    @OrderNumber        NCHAR(12),
    @StartDate          DATETIME2(0)  = NULL,
    @CalibratorIDs      NVARCHAR(300),
    @Note               NVARCHAR(255),
    @CarId              INT           = NULL,
    @LoggedInUserEmail  NVARCHAR(100) = NULL,
    @ReplaceCalibrators BIT           = 0     -- MBA-1081: 1 = the list is the exact set (rules 5-8)
--exec dbo.AssignCalibratorsToOrder @OrderNumber = N'LA25100557', @StartDate = '2025-03-17 16:23:00', @CalibratorIDs = '2,6,7,8', @Note = N'test record'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @LoggedInUserId INT;
    DECLARE @SourceId       TINYINT;

    SELECT
         @LoggedInUserId = d.UserId
        ,@SourceId       = d.SourceId
    FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) AS d;

    DECLARE @AssignDate DATE = CAST(@StartDate AS DATE);
    SET @ReplaceCalibrators = ISNULL(@ReplaceCalibrators, 0);

    /* Rule 8. dbo.ParseCSVToTable returns an empty piece for '1,,3', '1,3,' or ',1', read as 0 and
       dropped below; in replace mode that would quietly remove a calibrator instead of failing. */
    DECLARE @IdList NVARCHAR(300) = REPLACE(ISNULL(@CalibratorIDs, N''), N' ', N'');
    IF @ReplaceCalibrators = 1 AND @IdList <> N''
       AND (@IdList LIKE N'%[^0-9,]%' OR @IdList LIKE N'%,,%' OR @IdList LIKE N',%' OR @IdList LIKE N'%,')
        THROW 51000, 'Calibrator ids must be a comma-separated list of numbers when replacing the calibrators.', 1;
    IF @ReplaceCalibrators = 1 AND @CarId IS NOT NULL AND @AssignDate IS NULL
        THROW 51000, 'A date is required when replacing the calibrators of a car.', 1;

    DROP TABLE IF EXISTS #CalibratorIDs;
    CREATE TABLE #CalibratorIDs (CalibratorID INT PRIMARY KEY);

    INSERT #CalibratorIDs (CalibratorID)
    SELECT DISTINCT Value
    FROM dbo.ParseCSVToTable(@CalibratorIDs)
    WHERE Value > 0;

    IF EXISTS (
        SELECT 1
        FROM #CalibratorIDs AS u
        LEFT JOIN [dbo].[Users] AS ul ON u.CalibratorID = ul.ID
        WHERE ul.ID IS NULL
           OR (ul.IsActive = 0
               /* Rule 9: in replace mode, keeping someone means listing them, so an inactive
                  calibrator already live in the set being replaced is accepted (nothing is added
                  for them); only adding an inactive one is refused. */
               AND NOT (@ReplaceCalibrators = 1 AND EXISTS (
                   SELECT 1
                   FROM dbo.CalibratorsToWorkPlan AS cur
                   JOIN dbo.OrderWorkPlans AS owp ON owp.OrderWorkPlanId = cur.OrderWorkPlanId
                   WHERE owp.OrderNumber = @OrderNumber AND cur.CalibratorId = u.CalibratorID AND cur.IsDeleted = 0
                     AND ((@CarId IS NULL AND cur.CarId IS NULL)
                          OR (cur.CarId = @CarId AND cur.AssigmentDate = @AssignDate)))))
    )
        THROW 51000, 'Incorrect or inactive calibrators were found in list.', 1;

    DECLARE @WorkPlanId INT;

    SELECT @WorkPlanId = wp.OrderWorkPlanId
    FROM [dbo].[OrderWorkPlans] AS wp
    WHERE wp.OrderNumber = @OrderNumber;

    IF @WorkPlanId IS NULL
        THROW 51001, 'Order number was not found.', 1;

    DECLARE @Added TABLE (CalibratorID INT);

    BEGIN TRY
        BEGIN TRAN;
        /* MBA-1046 (CS PR #91): one writer at a time per order. The calibrators dialog fires one call
        per car and date at once (Promise.all), and AssignCarToOrder / RemoveCarAssignment /
        AssignCalibratorsToOrder all decide "does this person already have a live row?" before they
        write; two concurrent calls could both answer no and both insert. The lock is released at
        COMMIT or ROLLBACK. */
        DECLARE @OrderLock NVARCHAR(255) = CONCAT(N'MBA1046.OrderAssignment.', @WorkPlanId);
        DECLARE @OrderLockResult INT;
        EXEC @OrderLockResult = sys.sp_getapplock @Resource = @OrderLock, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 30000;
        IF @OrderLockResult < 0
            THROW 51046, 'Another change to this order''s assignments is still running; try again.', 1;


        UPDATE [dbo].[OrderWorkPlans]
        SET Notes = IIF(@Note IS NULL, Notes, @Note)
        WHERE OrderWorkPlanId = @WorkPlanId;

        /* Rule 2: with a car, the calibrator's no-car row goes onto it (one row per person). */
        IF @CarId IS NOT NULL
        BEGIN
            ;WITH nocar AS (
                SELECT cwp.*, ROW_NUMBER() OVER (PARTITION BY cwp.CalibratorId ORDER BY cwp.CalibratorsToWorkPlanId) AS rn
                FROM dbo.CalibratorsToWorkPlan AS cwp
                JOIN #CalibratorIDs AS c ON c.CalibratorID = cwp.CalibratorId
                WHERE cwp.OrderWorkPlanId = @WorkPlanId AND cwp.CarId IS NULL AND cwp.IsDeleted = 0)
            UPDATE nocar
            SET CarId         = @CarId,
                AssigmentDate = ISNULL(@AssignDate, AssigmentDate),
                UpdatedDate   = GETDATE(),
                UpdateUserID  = @LoggedInUserId
            OUTPUT inserted.CalibratorId INTO @Added (CalibratorID)
            WHERE rn = 1
              AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS x
                              WHERE x.OrderWorkPlanId = @WorkPlanId AND x.CalibratorId = nocar.CalibratorId
                                AND x.CarId = @CarId AND (@AssignDate IS NULL OR x.AssigmentDate = @AssignDate)
                                AND x.IsDeleted = 0);
        END;

        /* Rules 1 and 3: insert only where the person has no live row that already covers this. */
        INSERT dbo.CalibratorsToWorkPlan
            (OrderWorkPlanId, CalibratorId, AssigmentDate, UpdateUserID, CarId)
        OUTPUT inserted.CalibratorId INTO @Added (CalibratorID)
        SELECT @WorkPlanId, c.CalibratorID, @AssignDate, @LoggedInUserId, @CarId
        FROM #CalibratorIDs AS c
        WHERE NOT EXISTS (
            SELECT 1
            FROM dbo.CalibratorsToWorkPlan AS cwp
            WHERE cwp.OrderWorkPlanId = @WorkPlanId
              AND cwp.CalibratorID    = c.CalibratorID
              AND cwp.IsDeleted       = 0
              AND (@CarId IS NULL
                   OR (cwp.CarId = @CarId AND (@AssignDate IS NULL OR cwp.AssigmentDate = @AssignDate)))
        );

        /* Rule 4 */
        INSERT INTO [dbo].[CalibratorNotifications]
            ([CalibratorId]
            ,[OrderWorkPlanId]
            ,[NotificationText]
            ,[CreatedDate]
            ,[CreateUserId]
            ,[IsDeleted]
            ,[NotificationTypeId])
        SELECT DISTINCT
             a.CalibratorID
            ,@WorkPlanId
            ,CONCAT('Order ', @OrderNumber, ' was assigned.')
            ,GETDATE()
            ,ISNULL(@LoggedInUserId, 0)
            ,0
            ,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG = 'NewOrderNotification')
        FROM @Added AS a;

        /* Rules 5-7 (MBA-1081). Runs after the adds, so a listed calibrator's no-car row has
           already moved onto this car-day (rule 2) and is not a candidate. */
        IF @ReplaceCalibrators = 1
        BEGIN
            DECLARE @Plan    TABLE (Id INT PRIMARY KEY, Keep BIT NOT NULL);
            DECLARE @Removed TABLE (CalibratorID INT);

            IF @CarId IS NOT NULL
                /* Rule 5: Keep = 1 puts the row back on no car - the first row of a person whose
                   only live rows on the order are on this car-day (RemoveCarAssignment's test). */
                INSERT @Plan (Id, Keep)
                SELECT ca.CalibratorsToWorkPlanId,
                       IIF(ROW_NUMBER() OVER (PARTITION BY ca.CalibratorId ORDER BY ca.CalibratorsToWorkPlanId) = 1
                           AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS other
                                           WHERE other.OrderWorkPlanId = @WorkPlanId AND other.CalibratorId = ca.CalibratorId
                                             AND other.IsDeleted = 0
                                             AND (other.CarId IS NULL OR other.CarId <> @CarId OR other.AssigmentDate <> @AssignDate)), 1, 0)
                FROM dbo.CalibratorsToWorkPlan AS ca
                WHERE ca.OrderWorkPlanId = @WorkPlanId AND ca.CarId = @CarId AND ca.AssigmentDate = @AssignDate
                  AND ca.IsDeleted = 0
                  AND NOT EXISTS (SELECT 1 FROM #CalibratorIDs AS c WHERE c.CalibratorID = ca.CalibratorId);
            ELSE
                /* Rule 6: any date. */
                INSERT @Plan (Id, Keep)
                SELECT ca.CalibratorsToWorkPlanId, 0
                FROM dbo.CalibratorsToWorkPlan AS ca
                WHERE ca.OrderWorkPlanId = @WorkPlanId AND ca.CarId IS NULL AND ca.IsDeleted = 0
                  AND NOT EXISTS (SELECT 1 FROM #CalibratorIDs AS c WHERE c.CalibratorID = ca.CalibratorId);

            UPDATE ca
            SET IsDeleted    = IIF(p.Keep = 1, 0, 1),
                CarId        = IIF(p.Keep = 1, NULL, ca.CarId),
                UpdatedDate  = GETDATE(),
                UpdateUserID = @LoggedInUserId
            OUTPUT inserted.CalibratorId INTO @Removed (CalibratorID)
            FROM dbo.CalibratorsToWorkPlan AS ca
            JOIN @Plan AS p ON p.Id = ca.CalibratorsToWorkPlanId;

            /* Rule 7: same text and type as RemoveCarAssignment; the no-car set has no day. */
            INSERT INTO [dbo].[CalibratorNotifications]
                ([CalibratorId]
                ,[OrderWorkPlanId]
                ,[NotificationText]
                ,[CreatedDate]
                ,[CreateUserId]
                ,[IsDeleted]
                ,[NotificationTypeId])
            SELECT DISTINCT
                 r.CalibratorID
                ,@WorkPlanId
                ,IIF(@CarId IS NULL,
                     CONCAT('You''ve been unassigned from order #', RTRIM(@OrderNumber)),
                     CONCAT('You''ve been unassigned from order #', RTRIM(@OrderNumber), ' for ', @AssignDate))
                ,GETDATE()
                ,ISNULL(@LoggedInUserId, 0)
                ,0
                ,(SELECT StatusId FROM [dbo].[Statuses] WHERE StatusDescriptionENG = 'CancelOrderNotification')
            FROM @Removed AS r
            WHERE NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS still
                              WHERE still.OrderWorkPlanId = @WorkPlanId AND still.CalibratorId = r.CalibratorID
                                AND still.IsDeleted = 0
                                AND (@CarId IS NULL
                                     OR (still.CarId IS NOT NULL AND still.AssigmentDate = @AssignDate)));

            /* Rule 5: a car-day this call emptied is retired, as dbo.RemoveCarAssignment does. */
            IF @CarId IS NOT NULL AND EXISTS (SELECT 1 FROM @Removed)
               AND NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS left_on
                               WHERE left_on.OrderWorkPlanId = @WorkPlanId AND left_on.CarId = @CarId
                                 AND left_on.AssigmentDate = @AssignDate AND left_on.IsDeleted = 0)
            BEGIN
                UPDATE dbo.CarsToOrder
                SET IsDeleted    = 1,
                    UpdatedDate  = GETDATE(),
                    UpdateUserID = @LoggedInUserId
                WHERE OrderWorkPlanId = @WorkPlanId AND CarId = @CarId AND AssignDate = @AssignDate
                  AND IsDeleted = 0;

                DELETE @Plan;

                INSERT @Plan (Id, Keep)
                SELECT md.MeasurementDevicesToOrderHeadersId,
                       IIF(ROW_NUMBER() OVER (PARTITION BY md.MeasurementDeviceId ORDER BY md.MeasurementDevicesToOrderHeadersId) = 1
                           AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevicesToOrderHeaders AS other
                                           WHERE other.OrderWorkPlanId = @WorkPlanId AND other.MeasurementDeviceId = md.MeasurementDeviceId
                                             AND other.IsDeleted = 0
                                             AND (other.CarId IS NULL OR other.CarId <> @CarId OR other.AssigmentDate <> @AssignDate)), 1, 0)
                FROM dbo.MeasurementDevicesToOrderHeaders AS md
                WHERE md.OrderWorkPlanId = @WorkPlanId AND md.CarId = @CarId AND md.AssigmentDate = @AssignDate
                  AND md.IsDeleted = 0;

                UPDATE md
                SET IsDeleted    = IIF(p.Keep = 1, 0, 1),
                    CarId        = IIF(p.Keep = 1, NULL, md.CarId),
                    UpdatedDate  = GETDATE(),
                    UpdateUserID = @LoggedInUserId
                FROM dbo.MeasurementDevicesToOrderHeaders AS md
                JOIN @Plan AS p ON p.Id = md.MeasurementDevicesToOrderHeadersId;
            END;
        END;

        COMMIT TRAN;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH;
END
