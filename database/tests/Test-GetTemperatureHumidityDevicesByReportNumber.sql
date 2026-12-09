/*
    MBA-895: the device a report number belongs to, in Temperature & Humidity.   Writes and rolls back.

    Fixture, inside a rolled-back transaction: two live device rows of the Temperature & Humidity
    main category on two different work plans (A, B) and one of another category (C), all given
    made-up report numbers that do not exist in the data. Every write is keyed on
    (OrderDetailId, OrderDetailsItemId): the item id alone is not unique (database/CLAUDE.md).

    Expected:
      0  the category is found by the same rule as the procedure - FAIL, not SKIP, when it is not:
         that is the case the procedure throws on
      1  the Hebrew category name survived the deploy (the literal is intact)
      2  A's number returns exactly A, with its work plan and order line
      3  blanks around the typed number, and around the stored one, are ignored
      4  an empty or NULL number returns nothing
      5  a number that exists only in another category returns nothing
      6  a deleted device row is not returned, nor a cancelled one, nor one on a deleted order line
      7  a number on two live T&H rows returns both (the app calls it ambiguous)
      9  a device row on a cancelled work plan is not returned
      8  rolled back

    Run (local copy of STAGE, or STAGE):
        Invoke-CalibratorStageLocalSqlFile.ps1 -Path database\tests\Test-GetTemperatureHumidityDevicesByReportNumber.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Results TABLE (Step NVARCHAR(120), Result NVARCHAR(10), Detail NVARCHAR(300));

INSERT @Results
SELECT N'1. category name literal intact after deploy',
       IIF(OBJECT_DEFINITION(OBJECT_ID('dbo.GetTemperatureHumidityDevicesByReportNumber')) LIKE N'%טמפרטורה ולחות%', N'PASS', N'FAIL'),
       N'OBJECT_DEFINITION contains the Hebrew name';

/* the same rule as the procedure */
DECLARE @Th INT = (SELECT TOP (1) ID FROM dbo.MainCategories
                   WHERE LTRIM(RTRIM(MainCategoryName)) = N'טמפרטורה ולחות' AND ISNULL(IsDeleted, 0) = 0
                   ORDER BY ID);
IF @Th IS NULL
BEGIN
    INSERT @Results VALUES (N'0. Temperature & Humidity category found by name', N'FAIL',
                            N'no live MainCategories row with that name: the procedure throws 51000 here');
    SELECT Step, Result, Detail FROM @Results;
    RETURN;
END;
INSERT @Results VALUES (N'0. Temperature & Humidity category found by name', N'PASS', CONCAT(N'id ', @Th));

DECLARE @A INT, @AOd INT, @AWp INT, @B INT, @BOd INT, @BWp INT, @C INT, @COd INT;
SELECT TOP (1) @A = i.OrderDetailsItemId, @AOd = i.OrderDetailId, @AWp = od.OrderWorkPlanId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId AND ISNULL(wp.IsCancelled, 0) = 0
WHERE od.MainCategoryId = @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
ORDER BY i.OrderDetailsItemId DESC;
SELECT TOP (1) @B = i.OrderDetailsItemId, @BOd = i.OrderDetailId, @BWp = od.OrderWorkPlanId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId AND ISNULL(wp.IsCancelled, 0) = 0
WHERE od.MainCategoryId = @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
  AND od.OrderWorkPlanId <> @AWp
ORDER BY i.OrderDetailsItemId DESC;
SELECT TOP (1) @C = i.OrderDetailsItemId, @COd = i.OrderDetailId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId AND ISNULL(wp.IsCancelled, 0) = 0
WHERE od.MainCategoryId <> @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
ORDER BY i.OrderDetailsItemId DESC;

IF @A IS NULL OR @B IS NULL OR @C IS NULL
BEGIN
    INSERT @Results VALUES (N'all', N'SKIP', CONCAT(N'fixture missing: A ', @A, N', B ', @B, N', C ', @C));
    SELECT Step, Result, Detail FROM @Results;
    RETURN;
END;

DECLARE @NA NVARCHAR(100) = N'TEST-895-A/' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @NC NVARCHAR(100) = N'TEST-895-C/' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @Out TABLE (Step INT, OrderDetailsItemId INT, OrderWorkPlanId INT, OrderDetailId INT);
DECLARE @Typed NVARCHAR(100);

BEGIN TRAN;

UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailId = @AOd AND OrderDetailsItemId = @A;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NC WHERE OrderDetailId = @COd AND OrderDetailsItemId = @C;

INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 2 WHERE Step IS NULL;

/* 3: blanks typed around it, and stored around it */
SET @Typed = N'  ' + @NA + N' ';
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @Typed;
UPDATE @Out SET Step = 31 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = N' ' + @NA + N'  ' WHERE OrderDetailId = @AOd AND OrderDetailsItemId = @A;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 32 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailId = @AOd AND OrderDetailsItemId = @A;

/* 4 */
SET @Typed = N'   ';
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @Typed;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = NULL;
UPDATE @Out SET Step = 4 WHERE Step IS NULL;

/* 5 */
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NC;
UPDATE @Out SET Step = 5 WHERE Step IS NULL;

/* 7: the same number on B too */
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailId = @BOd AND OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 7 WHERE Step IS NULL;

/* 6: B deleted, then cancelled, then its order line deleted - each time only A is left */
UPDATE dbo.OrderDetailsItems SET IsDeleted = 1 WHERE OrderDetailId = @BOd AND OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 61 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET IsDeleted = 0, IsCancelled = 1 WHERE OrderDetailId = @BOd AND OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 62 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET IsCancelled = 0 WHERE OrderDetailId = @BOd AND OrderDetailsItemId = @B;
UPDATE dbo.OrderDetails SET IsDeleted = 1 WHERE OrderDetailId = @BOd;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 63 WHERE Step IS NULL;
UPDATE dbo.OrderDetails SET IsDeleted = 0 WHERE OrderDetailId = @BOd;

/* 9: B's work plan cancelled - only A is left */
UPDATE dbo.OrderWorkPlans SET IsCancelled = 1 WHERE OrderWorkPlanId = @BWp;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId, OrderDetailId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 9 WHERE Step IS NULL;

ROLLBACK;

INSERT @Results
SELECT N'2. the number returns exactly its device, work plan and order line',
       IIF(COUNT(*) = 1 AND MAX(OrderDetailsItemId) = @A AND MAX(OrderWorkPlanId) = @AWp AND MAX(OrderDetailId) = @AOd, N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' rows, item ', MAX(OrderDetailsItemId), N' (expected ', @A, N'), work plan ', MAX(OrderWorkPlanId),
              N', order line ', MAX(OrderDetailId), N' (expected ', @AOd, N')')
FROM @Out WHERE Step = 2;

INSERT @Results
SELECT N'3. blanks around the ' + IIF(s.Step = 31, N'typed', N'stored') + N' number are ignored',
       IIF((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step AND o.OrderDetailsItemId = @A AND o.OrderDetailId = @AOd) = 1
           AND (SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step) = 1, N'PASS', N'FAIL'),
       CONCAT((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step), N' rows')
FROM (VALUES (31), (32)) AS s (Step);

INSERT @Results
SELECT N'4. empty or NULL number: nothing', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' rows')
FROM @Out WHERE Step = 4;

INSERT @Results
SELECT N'5. a number only in another category: nothing', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' rows')
FROM @Out WHERE Step = 5;

INSERT @Results
SELECT CASE s.Step WHEN 61 THEN N'6. deleted device row' WHEN 62 THEN N'6. cancelled device row'
                   WHEN 63 THEN N'6. deleted order line' ELSE N'9. cancelled work plan' END + N' is not returned',
       IIF((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step) = 1
           AND (SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step AND o.OrderDetailsItemId = @A AND o.OrderDetailId = @AOd) = 1,
           N'PASS', N'FAIL'),
       CONCAT((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step), N' rows')
FROM (VALUES (61), (62), (63), (9)) AS s (Step);

INSERT @Results
SELECT N'7. a number on two live rows returns both',
       IIF(COUNT(*) = 2
           AND SUM(CASE WHEN (OrderDetailsItemId = @A AND OrderDetailId = @AOd) OR (OrderDetailsItemId = @B AND OrderDetailId = @BOd)
                        THEN 1 ELSE 0 END) = 2, N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' rows')
FROM @Out WHERE Step = 7;

INSERT @Results
SELECT N'8. rolled back', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' test numbers left')
FROM dbo.OrderDetailsItems WHERE MbaReportNumber IN (@NA, @NC);

SELECT Step, Result, Detail FROM @Results;
