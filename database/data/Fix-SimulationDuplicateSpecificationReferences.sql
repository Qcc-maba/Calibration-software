/*
    Fix-SimulationDuplicateSpecificationReferences.sql                                    MBA-1148 item 12
    ---------------------------------------------------------------------------------------------
    The "Reference Document" list of a Simulation device (SecondaryCategoryId 7) shows every document
    twice (Nofar, 1.6.19 station tests): dbo.SpecificationReference holds two live copies of each,
    created together on 2025-12-12 - "נתוני לקוח" (IDs 46 and 49) and "סיבולת יצרן" (47 and 50) on
    STAGE and PROD. dbo.GetAllSpecificationReferences lists them as they are, so the fix is the data.

    For every name that is live more than once in category 7 only, the lowest ID is kept and the
    others are retired (IsDeleted = 1, never deleted). Every reference to a retired ID is moved to the
    kept one first, so nothing points at a retired document:
        dbo.CalibrationCycles.SpecificationReferenceIds   (comma-separated IDs; a repeat is dropped)
        dbo.OrderDetailsItems.SpecificationReferenceIds   (the same)
        dbo.OrderDetailsItems.SpecificationReferenceId
        dbo.CustomerDevices.SpecificationReferenceId
    Other categories are not touched: a name shared across categories, or within another category,
    is kept apart on purpose (see the app's ReferenceDocumentationMultiField). The dry run lists any
    other in-category duplicates for information.

    @Apply  0 (default): writes nothing, shows what would change. 1: applies it in one transaction.
    Run on the local test copy, then STAGE, then PROD (the IDs are the same on both, checked
    2026-12-31; the script finds them by name, never by ID).
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;
DECLARE @CategoryId INT = 7; -- Simulation

DROP TABLE IF EXISTS #Map;
SELECT d.ID AS RetiredId, k.KeptId, d.Name
INTO #Map
FROM dbo.SpecificationReference AS d
CROSS APPLY (SELECT MIN(s.ID) AS KeptId
             FROM dbo.SpecificationReference AS s
             WHERE s.IsDeleted = 0 AND s.SecondaryCategoryId = d.SecondaryCategoryId
               AND LTRIM(RTRIM(s.Name)) = LTRIM(RTRIM(d.Name))) AS k
WHERE d.IsDeleted = 0 AND d.SecondaryCategoryId = @CategoryId AND d.ID <> k.KeptId;

/* the lists, split, mapped, repeats dropped, in their first order */
DROP TABLE IF EXISTS #Lists;
SELECT Src, RowKey1, RowKey2, OldList,
       NewList = (SELECT STRING_AGG(CAST(x.Id AS NVARCHAR(20)), N',') WITHIN GROUP (ORDER BY x.FirstPos)
                  FROM (SELECT Id = COALESCE(m.KeptId, TRY_CAST(LTRIM(RTRIM(v.value)) AS INT)),
                               FirstPos = MIN(v.ordinal)
                        FROM STRING_SPLIT(l.OldList, N',', 1) AS v
                        LEFT JOIN #Map AS m ON m.RetiredId = TRY_CAST(LTRIM(RTRIM(v.value)) AS INT)
                        WHERE TRY_CAST(LTRIM(RTRIM(v.value)) AS INT) IS NOT NULL
                        GROUP BY COALESCE(m.KeptId, TRY_CAST(LTRIM(RTRIM(v.value)) AS INT))) AS x)
INTO #Lists
FROM (SELECT Src = N'CalibrationCycles', RowKey1 = c.OrderDetailsItemId,
             RowKey2 = CONVERT(NVARCHAR(30), c.CalibrationCycleStartDate, 126), OldList = c.SpecificationReferenceIds
      FROM dbo.CalibrationCycles AS c
      WHERE EXISTS (SELECT 1 FROM STRING_SPLIT(c.SpecificationReferenceIds, N',') AS v
                    JOIN #Map AS m ON m.RetiredId = TRY_CAST(LTRIM(RTRIM(v.value)) AS INT))
      UNION ALL
      SELECT N'OrderDetailsItems', i.OrderDetailsItemId, CONVERT(NVARCHAR(30), i.OrderDetailId), i.SpecificationReferenceIds
      FROM dbo.OrderDetailsItems AS i
      WHERE EXISTS (SELECT 1 FROM STRING_SPLIT(i.SpecificationReferenceIds, N',') AS v
                    JOIN #Map AS m ON m.RetiredId = TRY_CAST(LTRIM(RTRIM(v.value)) AS INT))) AS l;

SELECT Step = N'documents retired', m.RetiredId, m.KeptId, m.Name FROM #Map AS m ORDER BY m.RetiredId;
SELECT Step = N'lists repointed', Src, RowKey1, RowKey2, OldList, NewList FROM #Lists ORDER BY Src, RowKey1, RowKey2;
SELECT Step = N'single ids repointed', Src = N'OrderDetailsItems', Rows = COUNT(*)
FROM dbo.OrderDetailsItems AS i JOIN #Map AS m ON m.RetiredId = i.SpecificationReferenceId
UNION ALL
SELECT N'single ids repointed', N'CustomerDevices', COUNT(*)
FROM dbo.CustomerDevices AS d JOIN #Map AS m ON m.RetiredId = d.SpecificationReferenceId;
/* for information only: same-name live documents in other categories are left alone */
SELECT Step = N'other in-category duplicates (not touched)', SecondaryCategoryId, Name, Ids = STRING_AGG(CAST(ID AS NVARCHAR(20)), N',')
FROM dbo.SpecificationReference
WHERE IsDeleted = 0 AND SecondaryCategoryId <> @CategoryId
GROUP BY SecondaryCategoryId, LTRIM(RTRIM(Name)), Name
HAVING COUNT(*) > 1;

IF @Apply = 1
BEGIN
    BEGIN TRANSACTION;

    UPDATE c SET SpecificationReferenceIds = l.NewList
    FROM dbo.CalibrationCycles AS c
    JOIN #Lists AS l ON l.Src = N'CalibrationCycles' AND l.RowKey1 = c.OrderDetailsItemId
                    AND l.RowKey2 = CONVERT(NVARCHAR(30), c.CalibrationCycleStartDate, 126);

    UPDATE i SET SpecificationReferenceIds = l.NewList
    FROM dbo.OrderDetailsItems AS i
    JOIN #Lists AS l ON l.Src = N'OrderDetailsItems' AND l.RowKey1 = i.OrderDetailsItemId
                    AND l.RowKey2 = CONVERT(NVARCHAR(30), i.OrderDetailId);

    UPDATE i SET SpecificationReferenceId = m.KeptId
    FROM dbo.OrderDetailsItems AS i JOIN #Map AS m ON m.RetiredId = i.SpecificationReferenceId;

    UPDATE d SET SpecificationReferenceId = m.KeptId
    FROM dbo.CustomerDevices AS d JOIN #Map AS m ON m.RetiredId = d.SpecificationReferenceId;

    UPDATE s SET IsDeleted = 1
    FROM dbo.SpecificationReference AS s JOIN #Map AS m ON m.RetiredId = s.ID;

    COMMIT TRANSACTION;
END;

SELECT Outcome = CASE WHEN @Apply = 1 THEN N'Applied' ELSE N'Dry run - nothing written' END,
       Retired = (SELECT COUNT(*) FROM #Map), ListsRepointed = (SELECT COUNT(*) FROM #Lists);
