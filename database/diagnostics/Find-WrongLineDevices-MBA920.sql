/*
    MBA-920: find devices the calibration wizard may have saved on the wrong order line.
    READ-ONLY. Run in SSMS on CalibratorProd (or Calibrator for STAGE). Writes nothing, creates nothing.

    Why: until the MBA-920 fix, dbo.GetOrderDetailsDevices returned every empty slot of a work plan
    under ONE arbitrary line (FIRST_VALUE ... PARTITION BY r.OrderDetailId, NULL for every empty slot).
    The wizard's Identification screen saves a device into an empty slot by that slot's OrderDetailId
    (dbo.AssignProductIdentificationData, which always sets IsManuallyAdded = 1). So a device meant for
    line B could be saved on line A of the same order. Line A was always one that still had empty slots
    of its own, since only empty slots shared the wrong id.

    What this lists: every live item with IsManuallyAdded = 1, in a work plan where ANOTHER live line
    (not deleted, not cancelled) has fewer live items than its OrderLineCnt, i.e. where the device may have
    belonged. Fit says how well it matches the bug:
        Overflow         its line now has MORE live items than its quantity: the strongest hint
        Within quantity  its line is not over its quantity. Line A may simply not be full yet, so the
                         device can still be misplaced; equally it can be exactly where it belongs.
        No quantity      its line has no OrderLineCnt, so there is nothing to overflow; weakest.

    What it cannot find:
    - A misplaced device whose intended line B was filled later (Add device, or its quantity edited):
      nothing is short any more, so the order is not listed.
    - The rest of the same save. AssignProductIdentificationData also writes the product type, main and
      secondary category and the quantity onto the slot's OrderDetailId, so line A may carry what was
      picked for line B. That UPDATE sets no UpdatedDate or UpdateUserID, so this database cannot show
      which lines it changed; compare a listed line with its Priority order line by hand.

    These are CANDIDATES, not proof. A calibrator adding an extra device on purpose ("Add device"), or
    identifying a device into its own line's slot, looks the same, and nothing records which slot was
    clicked. The bug sent all of a plan's empty slots to the same line, so a plan with exactly one
    overflowing line (OverflowLinesInPlan = 1) fits it best. Confirm each one with Nofar before moving
    anything.

    STAGE 2026-12-14 (first version, Overflow only): 45 items, 14 lines, 13 work plans (test data).
    PROD 2026-12-14 18:07 (first version): 1 Overflow item, 2897 on LA25106089, an empty record created
    2026-01-25, before the procedure existed.

    Result sets, in the order SSMS shows them:
        0. Database and run time.
        1. Summary: counts by Fit and the date range.
        2. One row per candidate device, with the order's short lines beside it.
        3. Line ids shared by two work plans (excluded above; expected empty on PROD).
*/
SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;   -- a read-only count; do not block the app

-- 0
SELECT DB_NAME() AS [Database], SYSDATETIME() AS RunAt;

IF OBJECT_ID('tempdb..#Lines') IS NOT NULL DROP TABLE #Lines;
SELECT od.OrderWorkPlanId, od.OrderDetailId, od.OrderLineCnt, od.OrdersProductTypeId, od.PartName,
       LineIsDeleted   = CAST(ISNULL(od.IsDeleted, 0) AS BIT),
       LineIsCancelled = CAST(ISNULL(od.IsCancelled, 0) AS BIT),
       Live = (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
               WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0)
INTO #Lines
FROM dbo.OrderDetails od
-- a line id on two work plans would be counted on both; listed in result set 3 instead
WHERE od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1);

IF OBJECT_ID('tempdb..#Cand') IS NOT NULL DROP TABLE #Cand;
SELECT l.*,
       Fit = CASE WHEN l.OrderLineCnt IS NULL THEN N'No quantity'
                  WHEN l.Live > l.OrderLineCnt THEN N'Overflow'
                  ELSE N'Within quantity' END,
       OverflowLinesInPlan = (SELECT COUNT(*) FROM #Lines o
                              WHERE o.OrderWorkPlanId = l.OrderWorkPlanId AND o.Live > o.OrderLineCnt
                                AND o.LineIsDeleted = 0 AND o.LineIsCancelled = 0),
       i.OrderDetailsItemId, i.SerialNumber, i.MbaReportNumber, i.DeviceModel,
       ItemCreatedDate = i.CreatedDate, i.CreatedByUserId
INTO #Cand
FROM #Lines l
JOIN dbo.OrderDetailsItems i ON i.OrderDetailId = l.OrderDetailId
                            AND ISNULL(i.IsDeleted, 0) = 0 AND i.IsManuallyAdded = 1
WHERE EXISTS (SELECT 1 FROM #Lines s
              WHERE s.OrderWorkPlanId = l.OrderWorkPlanId AND s.OrderDetailId <> l.OrderDetailId
                AND s.LineIsDeleted = 0 AND s.LineIsCancelled = 0
                AND s.Live < ISNULL(s.OrderLineCnt, 0));

-- 1
SELECT
    COUNT(*)                                                                    AS CandidateItems,
    SUM(CASE WHEN Fit = N'Overflow' THEN 1 ELSE 0 END)                          AS OverflowItems,
    SUM(CASE WHEN Fit = N'Within quantity' THEN 1 ELSE 0 END)                   AS WithinQuantityItems,
    SUM(CASE WHEN Fit = N'No quantity' THEN 1 ELSE 0 END)                       AS NoQuantityItems,
    COUNT(DISTINCT CASE WHEN Fit = N'Overflow' THEN OrderDetailId END)          AS OverflowingLines,
    COUNT(DISTINCT OrderWorkPlanId)                                             AS WorkPlans,
    MIN(ItemCreatedDate)                                                        AS FirstCreated,
    MAX(ItemCreatedDate)                                                        AS LastCreated,
    COUNT(DISTINCT CreatedByUserId)                                             AS CreatedByUsers,
    (SELECT COUNT(*) FROM dbo.OrderDetailsItems
     WHERE IsManuallyAdded = 1 AND ISNULL(IsDeleted, 0) = 0)                    AS AllLiveManualItems
FROM #Cand;

-- 2
SELECT
    wp.OrderNumber,
    c.OrderWorkPlanId,
    c.Fit,
    c.OverflowLinesInPlan,
    c.OrderDetailId        AS LineId,
    c.PartName             AS LinePart,
    opt.OrdersProductTypeName AS LineProductType,
    c.OrderLineCnt         AS LineQty,
    c.Live                 AS LineLiveItems,
    c.LineIsDeleted,
    c.LineIsCancelled,
    c.OrderDetailsItemId   AS ItemId,
    c.SerialNumber,
    c.MbaReportNumber,
    c.DeviceModel,
    c.ItemCreatedDate,
    CONCAT(u.FirstName, N' ', u.LastName) AS CreatedBy,
    -- the live lines of the same order that are still short: where the device may have belonged
    ShortLines = (SELECT STRING_AGG(CONCAT(s.OrderDetailId, N' ', s.PartName, N' (', s.Live, N'/', s.OrderLineCnt, N')'), N'; ')
                  FROM #Lines s
                  WHERE s.OrderWorkPlanId = c.OrderWorkPlanId AND s.OrderDetailId <> c.OrderDetailId
                    AND s.LineIsDeleted = 0 AND s.LineIsCancelled = 0
                    AND s.Live < ISNULL(s.OrderLineCnt, 0))
FROM #Cand c
JOIN dbo.OrderWorkPlans wp ON wp.OrderWorkPlanId = c.OrderWorkPlanId
LEFT JOIN dbo.OrdersProductTypes opt ON opt.OrdersProductTypeId = c.OrdersProductTypeId
LEFT JOIN dbo.Users u ON u.ID = c.CreatedByUserId
-- best fit first: within each Fit, orders with exactly one overflowing live line (an Overflow item on a
-- deleted or cancelled line has OverflowLinesInPlan 0 and must not jump ahead of them)
ORDER BY CASE c.Fit WHEN N'Overflow' THEN 0 WHEN N'Within quantity' THEN 1 ELSE 2 END,
         CASE WHEN c.OverflowLinesInPlan = 1 THEN 0 ELSE 1 END, c.OverflowLinesInPlan, c.ItemCreatedDate DESC,
         wp.OrderNumber, c.OrderDetailId, c.OrderDetailsItemId;

-- 3
SELECT od.OrderDetailId, od.OrderWorkPlanId, wp.OrderNumber, od.OrderLineCnt, od.PartName
FROM dbo.OrderDetails od
LEFT JOIN dbo.OrderWorkPlans wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE od.OrderDetailId IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
ORDER BY od.OrderDetailId, od.OrderWorkPlanId;

DROP TABLE #Cand;
DROP TABLE #Lines;
