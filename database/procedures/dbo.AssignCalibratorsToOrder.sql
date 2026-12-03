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
-- Validation:  THROWs 51000 if any listed id is missing or inactive in dbo.Users (unchanged),
--              51001 if the order number does not exist (from MBA-156).
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[AssignCalibratorsToOrder]
    @OrderNumber        NCHAR(12),
    @StartDate          DATETIME2(0)  = NULL,
    @CalibratorIDs      NVARCHAR(300),
    @Note               NVARCHAR(255),
    @CarId              INT           = NULL,
    @LoggedInUserEmail  NVARCHAR(100) = NULL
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
        WHERE ul.ID IS NULL OR ul.IsActive = 0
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

        COMMIT TRAN;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH;
END
