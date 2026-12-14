/*
    Test - GetOrderDetailsDevices returns each empty slot under its own order line (MBA-920)
    Run on STAGE with Invoke-CalibratorStageSqlFile.ps1. Read-only: it only EXECs the procedure into a
    temp table. Anything other than 'PASS' in Result is a failure.

    A line gets max(its live items, OrderLineCnt) slots; a slot with no item comes back with
    OrderDetailsItemId NULL. Those rows used to take OrderDetailId, OrderLineCnt and OrdersProductTypeId
    from FIRST_VALUE(...) OVER(PARTITION BY r.OrderDetailId), where r.OrderDetailId is NULL for every
    empty slot, so all of a work plan's empty slots came back as one arbitrary line. LA26101808 on STAGE
    (lines 55 x2, 56, 57 and 58's second slot) returned all five as line 58, and the validator showed
    five "awaiting device" cards for one line.

    For each work plan checked, per order line of the plan:
        rows returned for the line         = its slot count
        OrderLineCnt / OrdersProductTypeId = the line's own
    and no row names a line that is not on the plan.
        T1  LA26101808, the order the bug was reported on (SKIP where it does not exist)
        T2  the 20 most recent work plans with empty slots on two or more lines, every line counted (>= 1),
            and no OrderDetailId shared with another work plan (STAGE test data has one: 58)
*/
SET NOCOUNT ON;

-- Capture table shaped like the procedure's result (see Test-GetOrderDetailsDevicesCalibratorMabaNo.sql).
DECLARE @Cols NVARCHAR(MAX) = (
    SELECT STRING_AGG(CAST(QUOTENAME(CASE WHEN d.Dups > 1 THEN CONCAT(d.name, N'_', d.column_ordinal) ELSE d.name END)
                           + N' ' + d.system_type_name + N' NULL' AS NVARCHAR(MAX)), N', ')
           WITHIN GROUP (ORDER BY d.column_ordinal)
    FROM (SELECT name, column_ordinal, system_type_name, COUNT(*) OVER (PARTITION BY name) AS Dups
          FROM sys.dm_exec_describe_first_result_set(N'EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = 0', NULL, 0)
          WHERE name IS NOT NULL) d);
CREATE TABLE #Out (Dummy INT NULL);
EXEC (N'ALTER TABLE #Out ADD ' + @Cols);
ALTER TABLE #Out DROP COLUMN Dummy;

DECLARE @Plans TABLE (Test NVARCHAR(10), OrderWorkPlanId INT);

INSERT @Plans SELECT N'T1', wp.OrderWorkPlanId FROM dbo.OrderWorkPlans wp WHERE wp.OrderNumber = N'LA26101808';

INSERT @Plans
SELECT TOP 20 N'T2', s.OrderWorkPlanId
FROM (
    SELECT od.OrderWorkPlanId,
           SUM(CASE WHEN ic.c < od.OrderLineCnt THEN 1 ELSE 0 END) AS LinesWithEmptySlots,
           SUM(CASE WHEN od.OrderLineCnt IS NULL OR od.OrderLineCnt < 1 THEN 1 ELSE 0 END) AS UncountedLines
    FROM dbo.OrderDetails od
    OUTER APPLY (SELECT c = COUNT(*) FROM dbo.OrderDetailsItems i
                 WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) ic
    GROUP BY od.OrderWorkPlanId
) s
WHERE s.LinesWithEmptySlots >= 2 AND s.UncountedLines = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.OrderDetails od JOIN dbo.OrderDetails od2 ON od2.OrderDetailId = od.OrderDetailId
                  AND od2.OrderWorkPlanId <> od.OrderWorkPlanId
                  WHERE od.OrderWorkPlanId = s.OrderWorkPlanId)
ORDER BY s.OrderWorkPlanId DESC;

DECLARE @Results TABLE (Test NVARCHAR(10), WorkPlan INT, OrderNumber NVARCHAR(50), Lines INT, RowsReturned INT,
                        Wrong INT, Example NVARCHAR(300), Result NVARCHAR(80));
DECLARE @Test NVARCHAR(10), @Wp INT;

DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT Test, OrderWorkPlanId FROM @Plans;
OPEN c;
FETCH NEXT FROM c INTO @Test, @Wp;
WHILE @@FETCH_STATUS = 0
BEGIN
    TRUNCATE TABLE #Out;
    EXEC sp_executesql N'INSERT #Out EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = @Wp', N'@Wp INT', @Wp = @Wp;

    -- What each line of the plan should come back as.
    ;WITH lines AS (
        SELECT od.OrderDetailId, od.OrderLineCnt, od.OrdersProductTypeId,
               Slots = CASE WHEN ic.c > ISNULL(od.OrderLineCnt, 0) THEN ic.c ELSE ISNULL(od.OrderLineCnt, 0) END
        FROM dbo.OrderDetails od
        OUTER APPLY (SELECT c = COUNT(*) FROM dbo.OrderDetailsItems i
                     WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) ic
        WHERE od.OrderWorkPlanId = @Wp
    ),
    got AS (
        SELECT o.OrderDetailId, COUNT(*) AS Rows,
               SUM(CASE WHEN o.OrderLineCnt = l.OrderLineCnt AND o.OrdersProductTypeId = l.OrdersProductTypeId THEN 0 ELSE 1 END) AS BadValues
        FROM #Out o LEFT JOIN lines l ON l.OrderDetailId = o.OrderDetailId
        GROUP BY o.OrderDetailId
    ),
    checks AS (
        SELECT COALESCE(l.OrderDetailId, g.OrderDetailId) AS OrderDetailId,
               CASE WHEN l.OrderDetailId IS NULL THEN CONCAT(N'line ', g.OrderDetailId, N' is not on this plan, ', g.Rows, N' rows')
                    WHEN ISNULL(g.Rows, 0) <> CASE WHEN l.Slots < 1 THEN 1 ELSE l.Slots END
                      THEN CONCAT(N'line ', l.OrderDetailId, N': ', ISNULL(g.Rows, 0), N' rows, expected ', l.Slots)
                    WHEN g.BadValues > 0 THEN CONCAT(N'line ', l.OrderDetailId, N': ', g.BadValues, N' rows with another line''s count or product type')
               END AS Problem
        FROM lines l FULL JOIN got g ON g.OrderDetailId = l.OrderDetailId
    )
    INSERT @Results
    SELECT @Test, @Wp, (SELECT OrderNumber FROM dbo.OrderWorkPlans WHERE OrderWorkPlanId = @Wp),
           (SELECT COUNT(*) FROM dbo.OrderDetails WHERE OrderWorkPlanId = @Wp),
           (SELECT COUNT(*) FROM #Out),
           COUNT(k.Problem),
           MIN(k.Problem),
           CASE WHEN (SELECT COUNT(*) FROM #Out) = 0 THEN N'FAIL: no rows returned'
                WHEN COUNT(k.Problem) > 0 THEN N'FAIL: empty slots not under their own line'
                ELSE N'PASS' END
    FROM checks k;

    FETCH NEXT FROM c INTO @Test, @Wp;
END
CLOSE c; DEALLOCATE c;

IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T1')
    INSERT @Results (Test, Result) VALUES (N'T1', N'SKIP: LA26101808 is not on this server');
IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T2')
    INSERT @Results (Test, Result) VALUES (N'T2', N'SKIP: no work plan with empty slots on two lines');

DROP TABLE #Out;
SELECT * FROM @Results ORDER BY Test, WorkPlan;
