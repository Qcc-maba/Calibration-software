/*
    Test - GetOrderDetailsDevices returns each slot once, under its own order line (MBA-920)
    Run on STAGE with Invoke-CalibratorStageSqlFile.ps1. T1-T5 only EXEC the procedure into a temp table.
    T6 sets one line's OrderLineCnt to NULL inside a transaction and rolls it back, so nothing is left
    written. Anything other than 'PASS' in Result is a failure.

    A line gets max(its live items, OrderLineCnt) slots; a slot with no item comes back with
    OrderDetailsItemId NULL. Those rows used to take OrderDetailId, OrderLineCnt and OrdersProductTypeId
    from FIRST_VALUE(...) OVER(PARTITION BY r.OrderDetailId), where r.OrderDetailId is NULL for every
    empty slot, so all of a work plan's empty slots came back as one arbitrary line. LA26101808 on STAGE
    (lines 55 x2, 56, 57 and 58's second slot) returned all five as line 58, and the validator showed
    five "awaiting device" cards for one line. PR #130's review added three more ways to get rows wrong:
    a deleted device took a slot (and could push a live one out), a calibrator with two live assignments
    on the plan got every row twice, and a line with a NULL OrderLineCnt stopped at one slot.

    For each work plan checked:
        per order line: rows returned = its slot count, with the line's own OrderLineCnt / OrdersProductTypeId
        no row names a line that is not on the plan
        every live device of the plan comes back exactly once, and no deleted device comes back
        T1  LA26101808, the order the bug was reported on (SKIP where it does not exist)
        T2  the 20 most recent work plans with empty slots on two or more lines, every line counted (>= 1),
            and no OrderDetailId shared with another work plan (STAGE test data has one: 58)
        T3  a calibrator with two live assignments on one work plan, run as that calibrator
        T4  the most recent work plan where a deleted device ranks inside its line's slots
        T5  the most recent deleted device, asked for by @OrderDetailsItems as the wizard does: nothing comes
            back (decided 2026-12-14, PR #130 review 3: a returned dead row could be saved onto); and, as a
            positive control, a live device of the same plan asked for by id comes back exactly once
        T6  the most recent line with two or more live devices, its OrderLineCnt set to NULL (STAGE has no
            such line of its own): every device still comes back (the slot recursion used to stop at one)
    Every row must also carry its own line's categories (they came from r, which a slot after a line's
    devices, or on all but one item-less line, did not have). The ActualCalibrationDate half of that check
    cannot fail today (the procedure returns dbo.fnIsraelToday() on every row); it only guards a revert to r's value.
    Refuses to run on CalibratorProd.
*/
SET NOCOUNT ON;
-- T6 writes inside a transaction. XACT_ABORT rolls it back on any error, a batch-aborting one included,
-- and the TRY/CATCH below rolls back before rethrowing, so a failure never leaves a line at NULL under a lock.
SET XACT_ABORT ON;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-GetOrderDetailsDevicesEmptySlotLineIds writes inside a transaction (T6): not on PROD.', 1;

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

DECLARE @Plans TABLE (Test NVARCHAR(10), OrderWorkPlanId INT, Email NVARCHAR(255) NULL, NullQtyLine INT NULL);

INSERT @Plans (Test, OrderWorkPlanId, Email) SELECT N'T1', wp.OrderWorkPlanId, NULL FROM dbo.OrderWorkPlans wp WHERE wp.OrderNumber = N'LA26101808';

INSERT @Plans (Test, OrderWorkPlanId, Email)
SELECT TOP 20 N'T2', s.OrderWorkPlanId, NULL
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

INSERT @Plans (Test, OrderWorkPlanId, Email)
SELECT TOP 1 N'T3', c.OrderWorkPlanId, u.Email
FROM dbo.CalibratorsToWorkPlan c
JOIN dbo.Users u ON u.ID = c.CalibratorId
WHERE c.IsDeleted = 0 AND u.Email IS NOT NULL
  AND LEN(u.Email) <= 50   -- @LoggedInUserEmail is NVARCHAR(50): a longer address resolves no one, and T3 would test nothing
  AND EXISTS (SELECT 1 FROM dbo.OrderDetails od WHERE od.OrderWorkPlanId = c.OrderWorkPlanId)
GROUP BY c.OrderWorkPlanId, c.CalibratorId, u.Email
HAVING COUNT(*) > 1
ORDER BY c.OrderWorkPlanId DESC;

INSERT @Plans (Test, OrderWorkPlanId, Email)
SELECT TOP 1 N'T4', od.OrderWorkPlanId, NULL
FROM dbo.OrderDetails od
CROSS APPLY (SELECT c = COUNT(*) FROM dbo.OrderDetailsItems i
             WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) lv
JOIN (SELECT i.OrderDetailId, i.IsDeleted, rn = ROW_NUMBER() OVER (PARTITION BY i.OrderDetailId ORDER BY i.OrderDetailsItemId)
      FROM dbo.OrderDetailsItems i) r ON r.OrderDetailId = od.OrderDetailId
WHERE ISNULL(r.IsDeleted, 0) = 1
  AND r.rn <= CASE WHEN ISNULL(od.OrderLineCnt, 0) > lv.c THEN od.OrderLineCnt ELSE lv.c END
  AND od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
ORDER BY od.OrderWorkPlanId DESC;

INSERT @Plans (Test, OrderWorkPlanId, Email, NullQtyLine)
SELECT TOP 1 N'T6', od.OrderWorkPlanId, NULL, od.OrderDetailId
FROM dbo.OrderDetails od
WHERE (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
       WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) >= 2
  AND od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
ORDER BY od.OrderWorkPlanId DESC, od.OrderDetailId DESC;

DECLARE @Results TABLE (Test NVARCHAR(10), WorkPlan INT, OrderNumber NVARCHAR(50), Lines INT, RowsReturned INT,
                        Wrong INT, Example NVARCHAR(300), Result NVARCHAR(80));
DECLARE @Test NVARCHAR(10), @Wp INT, @Email NVARCHAR(255), @NullQtyLine INT;

DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT Test, OrderWorkPlanId, Email, NullQtyLine FROM @Plans;
OPEN c;
FETCH NEXT FROM c INTO @Test, @Wp, @Email, @NullQtyLine;
WHILE @@FETCH_STATUS = 0
BEGIN
    TRUNCATE TABLE #Out;
    BEGIN TRY
    IF @NullQtyLine IS NOT NULL
    BEGIN
        BEGIN TRAN;   -- T6: rolled back after its result is recorded, or in the CATCH below
        UPDATE dbo.OrderDetails SET OrderLineCnt = NULL WHERE OrderDetailId = @NullQtyLine AND OrderWorkPlanId = @Wp;
    END
    EXEC sp_executesql N'INSERT #Out EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = @Wp, @LoggedInUserEmail = @Email',
                       N'@Wp INT, @Email NVARCHAR(255)', @Wp = @Wp, @Email = @Email;

    -- What each line of the plan should come back as.
    ;WITH lines AS (
        SELECT od.OrderDetailId, od.OrderLineCnt, od.OrdersProductTypeId, od.MainCategoryId, od.SecondaryCategoryId,
               Slots = CASE WHEN ic.c > ISNULL(od.OrderLineCnt, 0) THEN ic.c ELSE ISNULL(od.OrderLineCnt, 0) END
        FROM dbo.OrderDetails od
        OUTER APPLY (SELECT c = COUNT(*) FROM dbo.OrderDetailsItems i
                     WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) ic
        WHERE od.OrderWorkPlanId = @Wp
    ),
    got AS (
        SELECT f.OrderDetailId, COUNT(*) AS Rows, SUM(f.Bad) AS BadValues, SUM(f.NoLineCols) AS RowsWithoutLineCols
        FROM (SELECT o.OrderDetailId,
                     -- every slot carries its line's categories. ActualCalibrationDate is dbo.fnIsraelToday() on every
                     -- row, so that half only guards a revert to r.[ActualCalibrationDate].
                     NoLineCols = CASE WHEN o.ActualCalibrationDate IS NOT NULL
                                        AND EXISTS (SELECT o.OrdersMainCategoryId, o.OrdersSecondaryCategoryId
                                                    INTERSECT SELECT l.MainCategoryId, l.SecondaryCategoryId)
                                       THEN 0 ELSE 1 END,
                     -- NULL-safe: a line with no product type must still match itself
                     Bad = CASE WHEN EXISTS (SELECT o.OrderLineCnt, o.OrdersProductTypeId
                                             INTERSECT SELECT l.OrderLineCnt, l.OrdersProductTypeId) THEN 0 ELSE 1 END
              FROM #Out o LEFT JOIN lines l ON l.OrderDetailId = o.OrderDetailId) f
        GROUP BY f.OrderDetailId
    ),
    items AS (   -- every item of the plan's lines, against how often it came back
        SELECT i.OrderDetailId, i.OrderDetailsItemId, Dead = ISNULL(i.IsDeleted, 0),
               Returned = (SELECT COUNT(*) FROM #Out o WHERE o.OrderDetailId = i.OrderDetailId
                                                         AND o.OrderDetailsItemId = i.OrderDetailsItemId)
        FROM dbo.OrderDetailsItems i
        WHERE i.OrderDetailId IN (SELECT OrderDetailId FROM lines)
    ),
    checks AS (
        SELECT CASE WHEN l.OrderDetailId IS NULL THEN CONCAT(N'line ', g.OrderDetailId, N' is not on this plan, ', g.Rows, N' rows')
                    WHEN ISNULL(g.Rows, 0) <> CASE WHEN l.Slots < 1 THEN 1 ELSE l.Slots END
                      THEN CONCAT(N'line ', l.OrderDetailId, N': ', ISNULL(g.Rows, 0), N' rows, expected ',
                                  CASE WHEN l.Slots < 1 THEN 1 ELSE l.Slots END)
                    WHEN g.BadValues > 0 THEN CONCAT(N'line ', l.OrderDetailId, N': ', g.BadValues, N' rows with another line''s count or product type')
                    WHEN g.RowsWithoutLineCols > 0 THEN CONCAT(N'line ', l.OrderDetailId, N': ', g.RowsWithoutLineCols,
                                                               N' rows without the line''s categories / ActualCalibrationDate')
               END AS Problem
        FROM lines l FULL JOIN got g ON g.OrderDetailId = l.OrderDetailId
        UNION ALL
        SELECT CASE WHEN t.Dead = 0 AND t.Returned <> 1
                      THEN CONCAT(N'live item ', t.OrderDetailsItemId, N' (line ', t.OrderDetailId, N') returned ', t.Returned, N' times')
                    WHEN t.Dead = 1 AND t.Returned > 0
                      THEN CONCAT(N'deleted item ', t.OrderDetailsItemId, N' (line ', t.OrderDetailId, N') returned')
               END
        FROM items t
    )
    INSERT @Results
    SELECT @Test, @Wp, (SELECT OrderNumber FROM dbo.OrderWorkPlans WHERE OrderWorkPlanId = @Wp),
           (SELECT COUNT(*) FROM dbo.OrderDetails WHERE OrderWorkPlanId = @Wp),
           (SELECT COUNT(*) FROM #Out),
           COUNT(k.Problem),
           MIN(k.Problem),
           CASE WHEN (SELECT COUNT(*) FROM #Out) = 0 THEN N'FAIL: no rows returned'
                WHEN COUNT(k.Problem) > 0 THEN N'FAIL: a slot missing, repeated or under another line'
                ELSE N'PASS' END
    FROM checks k;

    IF @@TRANCOUNT > 0 ROLLBACK;   -- T6's NULL count; @Results is a table variable and is kept
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH

    FETCH NEXT FROM c INTO @Test, @Wp, @Email, @NullQtyLine;
END
CLOSE c; DEALLOCATE c;

-- T5: the wizard asks for one device by id. A device deleted meanwhile returns nothing (decided 2026-12-14).
-- Positive control in the same case: a live device of the same plan, asked for by id, comes back exactly
-- once, so a procedure that returned nothing for every @OrderDetailsItems call cannot pass.
DECLARE @DelWp INT, @DelItem INT, @DelLine INT, @LiveItem INT, @LiveLine INT;
SELECT TOP 1 @DelWp = od.OrderWorkPlanId, @DelItem = i.OrderDetailsItemId, @DelLine = i.OrderDetailId,
             @LiveItem = lv.OrderDetailsItemId, @LiveLine = lv.OrderDetailId
FROM dbo.OrderDetailsItems i
JOIN dbo.OrderDetails od ON od.OrderDetailId = i.OrderDetailId
CROSS APPLY (SELECT TOP 1 li.OrderDetailsItemId, li.OrderDetailId
             FROM dbo.OrderDetailsItems li
             JOIN dbo.OrderDetails lod ON lod.OrderDetailId = li.OrderDetailId
             WHERE lod.OrderWorkPlanId = od.OrderWorkPlanId AND ISNULL(li.IsDeleted, 0) = 0
               AND li.OrderDetailsItemId NOT IN (SELECT OrderDetailsItemId FROM dbo.OrderDetailsItems GROUP BY OrderDetailsItemId HAVING COUNT(*) > 1)
               AND lod.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
             ORDER BY li.OrderDetailsItemId DESC) lv
WHERE ISNULL(i.IsDeleted, 0) = 1
  AND i.OrderDetailsItemId NOT IN (SELECT OrderDetailsItemId FROM dbo.OrderDetailsItems GROUP BY OrderDetailsItemId HAVING COUNT(*) > 1)
  AND od.OrderDetailId NOT IN (SELECT OrderDetailId FROM dbo.OrderDetails GROUP BY OrderDetailId HAVING COUNT(*) > 1)
ORDER BY i.OrderDetailsItemId DESC;

IF @DelItem IS NULL
    INSERT @Results (Test, Result) VALUES (N'T5', N'SKIP: no deleted device on a plan that also has a live one');
ELSE
BEGIN
    DECLARE @DelRows INT, @LiveRows INT, @LiveExact INT;
    TRUNCATE TABLE #Out;
    EXEC sp_executesql N'INSERT #Out EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = @Wp, @OrderDetailsItems = @Item',
                       N'@Wp INT, @Item INT', @Wp = @DelWp, @Item = @DelItem;
    SET @DelRows = (SELECT COUNT(*) FROM #Out);

    TRUNCATE TABLE #Out;
    EXEC sp_executesql N'INSERT #Out EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = @Wp, @OrderDetailsItems = @Item',
                       N'@Wp INT, @Item INT', @Wp = @DelWp, @Item = @LiveItem;
    SELECT @LiveRows = COUNT(*),
           @LiveExact = SUM(CASE WHEN OrderDetailsItemId = @LiveItem AND OrderDetailId = @LiveLine THEN 1 ELSE 0 END)
    FROM #Out;

    INSERT @Results
    SELECT N'T5', @DelWp, (SELECT OrderNumber FROM dbo.OrderWorkPlans WHERE OrderWorkPlanId = @DelWp), NULL,
           @DelRows + @LiveRows,
           @DelRows + IIF(@LiveRows = 1 AND @LiveExact = 1, 0, 1),
           CONCAT(N'deleted item ', @DelItem, N': ', @DelRows, N' rows; live item ', @LiveItem, N': ', @LiveRows, N' rows'),
           CASE WHEN @DelRows <> 0 THEN N'FAIL: a deleted device came back'
                WHEN NOT (@LiveRows = 1 AND @LiveExact = 1) THEN N'FAIL: a live device asked for by id did not come back once'
                ELSE N'PASS' END;
END

IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T1')
    INSERT @Results (Test, Result) VALUES (N'T1', N'SKIP: LA26101808 is not on this server');
IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T2')
    INSERT @Results (Test, Result) VALUES (N'T2', N'SKIP: no work plan with empty slots on two lines');
IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T6')
    INSERT @Results (Test, Result) VALUES (N'T6', N'SKIP: no line with two live devices');
IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T3')
    INSERT @Results (Test, Result) VALUES (N'T3', N'SKIP: no calibrator with two live assignments on one plan');
IF NOT EXISTS (SELECT 1 FROM @Plans WHERE Test = N'T4')
    INSERT @Results (Test, Result) VALUES (N'T4', N'SKIP: no deleted device inside a line''s slots');

DROP TABLE #Out;
SELECT * FROM @Results ORDER BY Test, WorkPlan;
