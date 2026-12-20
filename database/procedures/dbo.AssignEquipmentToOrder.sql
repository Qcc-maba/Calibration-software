-- =============================================
-- Proc:        dbo.AssignEquipmentToOrder
-- Jira:        MBA-158 "Create a SP To save the equipment placement"
--              (parent MBA-89 "Assign equipment to the order")
-- Original:    Eduard Kudlaiev, 02/04/2025.
--              MBA-1111 (2026-12-20): one car-day at a time, so each day of a multi-day order
--              keeps its own equipment.
--
-- Description: Saves the equipment of ONE car-day of an order, or the order's equipment that is
--              on no car yet. This is the write behind api.equipment.assignEquipmentToOrder in the
--              app (the "Assign equipment to order" dialog, Save button), called once per date.
--
-- Why MBA-1111 changed it: every save soft-deleted ALL of the order's live equipment rows,
-- whatever their car or date, and re-inserted the list on the one car and date it was given.
-- Editing one day therefore wiped every other day, and the dialog's parallel one-call-per-date
-- save (Promise.all) raced on the same delete-all, so a multi-day save could keep only the last
-- day to finish (STAGE orders LA26104147 / LA26104808 / LA26101807, reported under MBA-1046).
--
-- The rules (same shape as dbo.AssignCalibratorsToOrder @ReplaceCalibrators = 1, MBA-1081):
--   1. With a @CarId, the list is that car-day's exact set: (order, @CarId, @CheckDate). A device
--      live on that car-day and not in the list is soft-deleted; a listed device not there yet
--      is inserted; a listed device already there is left alone (duplicates of it are dropped).
--      Rows of the order on other cars or other dates are never touched.
--   2. With no @CarId (NULL or 0), the list is the order's exact set of devices on NO car. Those
--      rows have no date (MBA-1046 decision 2026-12-15, Jira 39001), whatever @CheckDate says.
--      dbo.AssignCarToOrder adopts them onto the next car-day it creates.
--   3. A device added to a car-day leaves the order's no-car set (its no-car rows are dropped),
--      as dbo.AssignCarToOrder does when it adopts one: "on no car" means "not on a car yet".
--   4. A device unticked on a car-day is soft-deleted, also when that was its last day on the
--      order. Unlike dbo.RemoveCarAssignment (which removes the whole car-day and so puts a
--      device's last row back on no car), here the coordinator removed that device on purpose.
--   5. A car call needs a date, and the car must be on the order that day (a live CarsToOrder
--      row). Before, a car call for a day the car did not drive wrote a row no screen showed.
--   6. An empty or NULL list means "nothing" for that car-day (or for no car). A list holding
--      anything but ids, commas and spaces, or an empty piece, is refused: every device not
--      listed is removed, so a garbled list must not get through.
--   7. Every ADDED device must exist and be 'Available' (the original rule). A device already
--      live in the set being replaced is accepted whatever its status, so a day whose device
--      went out for calibration since can still be saved.
--   8. One writer at a time per order: the same sp_getapplock as dbo.AssignCarToOrder,
--      dbo.RemoveCarAssignment and dbo.AssignCalibratorsToOrder (MBA-1046), so the dialog's
--      parallel per-date calls, and a car move running at the same moment, cannot interleave.
--
-- Inputs:
--   @OrderID            NVARCHAR(100) - the ORDER NUMBER (OrderWorkPlans.OrderNumber,
--                                        e.g. 'SO25000153'), NOT the OrderWorkPlanId.
--   @EquipmentIDs       NVARCHAR(MAX) - CSV of MeasurementDevices.ID: the exact set (rules 1, 2).
--   @CheckDate          DATE          - the car-day's date; required with a car, ignored without.
--   @LoggedInUserEmail  NVARCHAR(100) - caller; resolved to UserId via dbo.GetSourceFilterByEmail.
--   @CarId              INT           - the car-day's car; NULL or 0 = the no-car set.
-- Same name and parameters as before, so the app's call does not change.
--
-- Output:      None (no result set).
-- Errors:      51000 bad list, car call with no date, car not on the order that day, or an added
--                    device missing / not Available;
--              51001 order number not found or cancelled;
--              51046 another change to the order's assignments is still running (lock timeout).
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[AssignEquipmentToOrder]
    @OrderID           NVARCHAR(100),
    @EquipmentIDs      NVARCHAR(MAX)  = '',
    @CheckDate         DATE           = NULL,
    @LoggedInUserEmail NVARCHAR(100)  = NULL,
    @CarId             INT            = NULL
/*
EXEC dbo.AssignEquipmentToOrder @OrderID = 'SO25000153', @EquipmentIDs = '578,579', @CheckDate = '2026-12-21', @CarId = 3
*/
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

    DECLARE @Car  INT  = NULLIF(@CarId, 0);
    /* Rule 2: the no-car set has no date. */
    DECLARE @Date DATE = IIF(@Car IS NULL, NULL, @CheckDate);

    /* Rule 6. dbo.ParseCSVToTable returns an empty piece for '1,,3', '1,3,' or ',1'. */
    DECLARE @IdList NVARCHAR(MAX) = REPLACE(ISNULL(@EquipmentIDs, N''), N' ', N'');
    IF @IdList <> N''
       AND (@IdList LIKE N'%[^0-9,]%' OR @IdList LIKE N'%,,%' OR @IdList LIKE N',%' OR @IdList LIKE N'%,')
        THROW 51000, 'Equipment ids must be a comma-separated list of numbers.', 1;

    /* Rule 5. */
    IF @Car IS NOT NULL AND @Date IS NULL
        THROW 51000, 'A date is required when saving the equipment of a car.', 1;

    DECLARE @OrderWorkPlanId INT;
    SELECT @OrderWorkPlanId = wp.OrderWorkPlanId
    FROM [dbo].[OrderWorkPlans] AS wp
    WHERE wp.OrderNumber = @OrderID AND wp.IsCancelled = 0;

    IF @OrderWorkPlanId IS NULL
        THROW 51001, 'Order number was not found or is cancelled.', 1;

    DROP TABLE IF EXISTS #Wanted;
    CREATE TABLE #Wanted (EquipmentId INT PRIMARY KEY);

    INSERT #Wanted (EquipmentId)
    SELECT DISTINCT TRY_CAST(p.Value AS INT)
    FROM dbo.ParseCSVToTable(@IdList) AS p
    WHERE @IdList <> N'' AND TRY_CAST(p.Value AS INT) > 0;

    BEGIN TRY
        BEGIN TRAN;

        /* Rule 8 (MBA-1046, CS PR #91): released at COMMIT or ROLLBACK. */
        DECLARE @OrderLock NVARCHAR(255) = CONCAT(N'MBA1046.OrderAssignment.', @OrderWorkPlanId);
        DECLARE @OrderLockResult INT;
        EXEC @OrderLockResult = sys.sp_getapplock @Resource = @OrderLock, @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 30000;
        IF @OrderLockResult < 0
            THROW 51046, 'Another change to this order''s assignments is still running; try again.', 1;

        /* Rule 5, read under the lock: a car move may be running. */
        IF @Car IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM [dbo].[CarsToOrder] AS c
            WHERE c.OrderWorkPlanId = @OrderWorkPlanId AND c.CarId = @Car AND c.AssignDate = @Date AND c.IsDeleted = 0)
            THROW 51000, 'The car is not on this order on that date.', 1;

        /* The set being replaced: the car-day, or the order's no-car rows. */
        DROP TABLE IF EXISTS #Current;
        SELECT md.MeasurementDevicesToOrderHeadersId AS Id, md.MeasurementDeviceId AS EquipmentId,
               ROW_NUMBER() OVER (PARTITION BY md.MeasurementDeviceId ORDER BY md.MeasurementDevicesToOrderHeadersId) AS rn
        INTO #Current
        FROM [dbo].[MeasurementDevicesToOrderHeaders] AS md
        WHERE md.OrderWorkPlanId = @OrderWorkPlanId AND md.IsDeleted = 0
          AND ((@Car IS NULL AND md.CarId IS NULL)
               OR (md.CarId = @Car AND md.AssigmentDate = @Date));

        /* Rule 7: only devices being added must be Available. */
        IF EXISTS (
            SELECT 1
            FROM #Wanted AS w
            LEFT JOIN [dbo].[MeasurementDevices] AS e ON e.ID = w.EquipmentId
            LEFT JOIN [dbo].[Statuses]           AS s ON s.StatusId = e.MeasurementDeviceStatusId
            WHERE NOT EXISTS (SELECT 1 FROM #Current AS cur WHERE cur.EquipmentId = w.EquipmentId)
              AND (e.ID IS NULL OR e.IsDeleted = 1 OR ISNULL(s.StatusDescriptionENG, N'') <> N'Available'))
            THROW 51000, 'Incorrect or inactive equipment were found in list or equipment not in available state.', 1;

        /* Rules 1, 2, 4: unticked devices leave the set; duplicates of a kept device are dropped. */
        UPDATE md
        SET IsDeleted    = 1,
            UpdatedDate  = GETDATE(),
            UpdateUserID = @LoggedInUserId
        FROM [dbo].[MeasurementDevicesToOrderHeaders] AS md
        JOIN #Current AS cur ON cur.Id = md.MeasurementDevicesToOrderHeadersId
        WHERE cur.rn > 1
           OR NOT EXISTS (SELECT 1 FROM #Wanted AS w WHERE w.EquipmentId = cur.EquipmentId);

        /* Rules 1, 2: add what is not there yet. */
        INSERT [dbo].[MeasurementDevicesToOrderHeaders]
        (
            OrderWorkPlanId,
            MeasurementDeviceId,
            CreatedByUserId,
            AssigmentDate,      -- explicit NULL for no car: the column defaults to today
            UpdateUserID,
            CarId
        )
        SELECT @OrderWorkPlanId, w.EquipmentId, @LoggedInUserId, @Date, @LoggedInUserId, @Car
        FROM #Wanted AS w
        WHERE NOT EXISTS (SELECT 1 FROM #Current AS cur WHERE cur.EquipmentId = w.EquipmentId);

        /* Rule 3: a device now on a car-day is no longer "not on a car yet". */
        IF @Car IS NOT NULL
            UPDATE md
            SET IsDeleted    = 1,
                UpdatedDate  = GETDATE(),
                UpdateUserID = @LoggedInUserId
            FROM [dbo].[MeasurementDevicesToOrderHeaders] AS md
            JOIN #Wanted AS w ON w.EquipmentId = md.MeasurementDeviceId
            WHERE md.OrderWorkPlanId = @OrderWorkPlanId AND md.CarId IS NULL AND md.IsDeleted = 0;

        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH
END
GO
