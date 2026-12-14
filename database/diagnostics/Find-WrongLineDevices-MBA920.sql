/*
    MBA-920: find devices the calibration wizard may have saved on the wrong order line.
    READ-ONLY. Run in SSMS on CalibratorProd (or Calibrator for STAGE). Writes nothing, creates nothing.

    Why: until the MBA-920 fix, dbo.GetOrderDetailsDevices returned every empty slot of a work plan
    under ONE arbitrary line (FIRST_VALUE ... PARTITION BY r.OrderDetailId, NULL for every empty slot).
    The wizard's Identification screen saves a device into an empty slot by that slot's OrderDetailId
    (dbo.AssignProductIdentificationData, which always sets IsManuallyAdded = 1). So a device meant for
    line B could be saved on line A of the same order.

    What such a device looks like afterwards, and what this script lists:
        a live item with IsManuallyAdded = 1
        on a line with MORE live items than its OrderLineCnt   (line A, overflowing)
        in a work plan where another line has FEWER             (line B, still short)

    These are CANDIDATES, not proof. A calibrator adding an extra device on purpose ("Add device")
    looks exactly the same, and nothing records which slot was clicked. A stronger hint: the bug sent
    all of a plan's empty slots to the same line, so a plan with exactly one overflowing line
    (OverflowLinesInPlan = 1) fits the bug best. Confirm each one with Nofar before moving anything.

    STAGE 2026-12-14: 45 items, 14 lines, 13 work plans (test data).

    Result sets:
        1. Summary: counts and date range.
        2. One row per candidate device, with the short lines of the same order beside it.
        3. Line ids shared by two work plans (excluded above; expected empty on PROD).
*/
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;   -- a read-only count; do not block the app

SELECT DB_NAME() AS [Database], SYSDATETIME() AS RunAt;

;WITH lines AS (
    SELECT od.OrderWorkPlanId, od.OrderDetailId, od.OrderLineCnt, od.OrdersProductTypeId, od.PartName,
           od.IsDeleted AS LineIsDeleted, od.IsCancelled AS LineIsCancelled,
           Live = (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
                   WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0)
    FROM dbo.OrderDetails od
    -- a line id on two work plans would be counted on both; listed in result set 3 instead
    WHERE od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
),
overflow AS (
    SELECT l.*, OverflowLinesInPlan = COUNT(*) OVER (PARTITION BY l.OrderWorkPlanId)
    FROM lines l
    WHERE l.Live > ISNULL(l.OrderLineCnt, 0)
      AND EXISTS (SELECT 1 FROM lines s
                  WHERE s.OrderWorkPlanId = l.OrderWorkPlanId AND s.OrderDetailId <> l.OrderDetailId
                    AND s.Live < ISNULL(s.OrderLineCnt, 0))
),
cand AS (
    SELECT o.*, i.OrderDetailsItemId, i.SerialNumber, i.MbaReportNumber, i.DeviceModel,
           i.CreatedDate AS ItemCreatedDate, i.CreatedByUserId
    FROM overflow o
    JOIN dbo.OrderDetailsItems i ON i.OrderDetailId = o.OrderDetailId
                                AND ISNULL(i.IsDeleted, 0) = 0 AND i.IsManuallyAdded = 1
)
SELECT
    COUNT(*)                                                          AS CandidateItems,
    COUNT(DISTINCT OrderDetailId)                                     AS OverflowingLines,
    COUNT(DISTINCT OrderWorkPlanId)                                   AS WorkPlans,
    COUNT(DISTINCT CASE WHEN OverflowLinesInPlan = 1 THEN OrderWorkPlanId END) AS PlansWithOneOverflowingLine,
    MIN(ItemCreatedDate)                                              AS FirstCreated,
    MAX(ItemCreatedDate)                                              AS LastCreated,
    COUNT(DISTINCT CreatedByUserId)                                   AS CreatedByUsers,
    (SELECT COUNT(*) FROM dbo.OrderDetailsItems
     WHERE IsManuallyAdded = 1 AND ISNULL(IsDeleted, 0) = 0)          AS AllLiveManualItems
FROM cand;

;WITH lines AS (
    SELECT od.OrderWorkPlanId, od.OrderDetailId, od.OrderLineCnt, od.OrdersProductTypeId, od.PartName,
           od.IsDeleted AS LineIsDeleted, od.IsCancelled AS LineIsCancelled,
           Live = (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
                   WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0)
    FROM dbo.OrderDetails od
    WHERE od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
),
overflow AS (
    SELECT l.*, OverflowLinesInPlan = COUNT(*) OVER (PARTITION BY l.OrderWorkPlanId)
    FROM lines l
    WHERE l.Live > ISNULL(l.OrderLineCnt, 0)
      AND EXISTS (SELECT 1 FROM lines s
                  WHERE s.OrderWorkPlanId = l.OrderWorkPlanId AND s.OrderDetailId <> l.OrderDetailId
                    AND s.Live < ISNULL(s.OrderLineCnt, 0))
)
SELECT
    wp.OrderNumber,
    o.OrderWorkPlanId,
    o.OverflowLinesInPlan,
    o.OrderDetailId        AS LineId,
    o.PartName             AS LinePart,
    opt.OrdersProductTypeName AS LineProductType,
    o.OrderLineCnt         AS LineQty,
    o.Live                 AS LineLiveItems,
    i.OrderDetailsItemId   AS ItemId,
    i.SerialNumber,
    i.MbaReportNumber,
    i.DeviceModel,
    i.CreatedDate          AS ItemCreatedDate,
    CONCAT(u.FirstName, N' ', u.LastName) AS CreatedBy,
    -- the lines of the same order that are still short: where the device may have belonged
    ShortLines = (SELECT STRING_AGG(CONCAT(s.OrderDetailId, N' ', s.PartName, N' (', s.Live, N'/', s.OrderLineCnt, N')'), N'; ')
                  FROM lines s
                  WHERE s.OrderWorkPlanId = o.OrderWorkPlanId AND s.OrderDetailId <> o.OrderDetailId
                    AND s.Live < ISNULL(s.OrderLineCnt, 0)),
    o.LineIsDeleted,
    o.LineIsCancelled
FROM overflow o
JOIN dbo.OrderDetailsItems i ON i.OrderDetailId = o.OrderDetailId
                            AND ISNULL(i.IsDeleted, 0) = 0 AND i.IsManuallyAdded = 1
JOIN dbo.OrderWorkPlans wp ON wp.OrderWorkPlanId = o.OrderWorkPlanId
LEFT JOIN dbo.OrdersProductTypes opt ON opt.OrdersProductTypeId = o.OrdersProductTypeId
LEFT JOIN dbo.Users u ON u.ID = i.CreatedByUserId
ORDER BY o.OverflowLinesInPlan, i.CreatedDate DESC, wp.OrderNumber, o.OrderDetailId, i.OrderDetailsItemId;

SELECT od.OrderDetailId, od.OrderWorkPlanId, wp.OrderNumber, od.OrderLineCnt, od.PartName
FROM dbo.OrderDetails od
LEFT JOIN dbo.OrderWorkPlans wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE od.OrderDetailId IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
ORDER BY od.OrderDetailId, od.OrderWorkPlanId;
