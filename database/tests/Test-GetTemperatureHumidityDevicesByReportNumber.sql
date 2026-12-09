/*
    MBA-895: the device a report number belongs to, in Temperature & Humidity.   Writes and rolls back.

    Fixture, inside a rolled-back transaction: two live device rows of the Temperature & Humidity
    main category (A, B) and one of another category (C), all given made-up report numbers that do
    not exist in the data.

    Expected:
      1  the Hebrew category name survived the deploy (the literal is intact)
      2  A's number returns exactly A, with its order work plan
      3  blanks around the typed number, and around the stored one, are ignored
      4  an empty or NULL number returns nothing
      5  a number that exists only in another category returns nothing
      6  a deleted device row is not returned, nor a cancelled one, nor one on a deleted order line
      7  a number on two live T&H rows returns both (the app calls it ambiguous)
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

DECLARE @Th INT = (SELECT TOP (1) ID FROM dbo.MainCategories WHERE LTRIM(RTRIM(MainCategoryName)) = N'טמפרטורה ולחות' ORDER BY ID);

DECLARE @A INT, @AOd INT, @AWp INT, @B INT, @BOd INT, @C INT;
SELECT TOP (1) @A = i.OrderDetailsItemId, @AOd = i.OrderDetailId, @AWp = od.OrderWorkPlanId
FROM dbo.OrderDetailsItems AS i JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
WHERE od.MainCategoryId = @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
ORDER BY i.OrderDetailsItemId DESC;
SELECT TOP (1) @B = i.OrderDetailsItemId, @BOd = i.OrderDetailId
FROM dbo.OrderDetailsItems AS i JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
WHERE od.MainCategoryId = @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
  AND i.OrderDetailId <> @AOd
ORDER BY i.OrderDetailsItemId DESC;
SELECT TOP (1) @C = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
WHERE od.MainCategoryId <> @Th AND ISNULL(i.IsDeleted, 0) = 0 AND ISNULL(i.IsCancelled, 0) = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
ORDER BY i.OrderDetailsItemId DESC;

IF @Th IS NULL OR @A IS NULL OR @B IS NULL OR @C IS NULL
BEGIN
    SELECT N'all' AS Step, N'SKIP' AS Result,
           CONCAT(N'fixture missing: category ', @Th, N', A ', @A, N', B ', @B, N', C ', @C) AS Detail;
    RETURN;
END;

DECLARE @NA NVARCHAR(100) = N'TEST-895-A/' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @NC NVARCHAR(100) = N'TEST-895-C/' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @Out TABLE (Step INT, OrderDetailsItemId INT, OrderWorkPlanId INT);
DECLARE @Typed NVARCHAR(100);

BEGIN TRAN;

UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailsItemId = @A;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NC WHERE OrderDetailsItemId = @C;

INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 2 WHERE Step IS NULL;

/* 3: blanks typed around it, and stored around it */
SET @Typed = N'  ' + @NA + N' ';
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @Typed;
UPDATE @Out SET Step = 31 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = N' ' + @NA + N'  ' WHERE OrderDetailsItemId = @A;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 32 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailsItemId = @A;

/* 4 */
SET @Typed = N'   ';
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @Typed;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = NULL;
UPDATE @Out SET Step = 4 WHERE Step IS NULL;

/* 5 */
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NC;
UPDATE @Out SET Step = 5 WHERE Step IS NULL;

/* 7: the same number on B too */
UPDATE dbo.OrderDetailsItems SET MbaReportNumber = @NA WHERE OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 7 WHERE Step IS NULL;

/* 6: B deleted, then cancelled, then its order line deleted - each time only A is left */
UPDATE dbo.OrderDetailsItems SET IsDeleted = 1 WHERE OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 61 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET IsDeleted = 0, IsCancelled = 1 WHERE OrderDetailsItemId = @B;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 62 WHERE Step IS NULL;
UPDATE dbo.OrderDetailsItems SET IsCancelled = 0 WHERE OrderDetailsItemId = @B;
UPDATE dbo.OrderDetails SET IsDeleted = 1 WHERE OrderDetailId = @BOd;
INSERT @Out (OrderDetailsItemId, OrderWorkPlanId) EXEC dbo.GetTemperatureHumidityDevicesByReportNumber @ReportNumber = @NA;
UPDATE @Out SET Step = 63 WHERE Step IS NULL;

ROLLBACK;

INSERT @Results
SELECT N'2. the number returns exactly its device and work plan',
       IIF(COUNT(*) = 1 AND MAX(OrderDetailsItemId) = @A AND MAX(OrderWorkPlanId) = @AWp, N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' rows, item ', MAX(OrderDetailsItemId), N' (expected ', @A, N'), work plan ', MAX(OrderWorkPlanId))
FROM @Out WHERE Step = 2;

INSERT @Results
SELECT N'3. blanks around the ' + IIF(s.Step = 31, N'typed', N'stored') + N' number are ignored',
       IIF((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step AND o.OrderDetailsItemId = @A) = 1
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
SELECT N'6. ' + CASE s.Step WHEN 61 THEN N'deleted device row' WHEN 62 THEN N'cancelled device row' ELSE N'deleted order line' END
       + N' is not returned',
       IIF((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step) = 1
           AND (SELECT MAX(o.OrderDetailsItemId) FROM @Out AS o WHERE o.Step = s.Step) = @A, N'PASS', N'FAIL'),
       CONCAT((SELECT COUNT(*) FROM @Out AS o WHERE o.Step = s.Step), N' rows')
FROM (VALUES (61), (62), (63)) AS s (Step);

INSERT @Results
SELECT N'7. a number on two live rows returns both',
       IIF(COUNT(*) = 2 AND MIN(OrderDetailsItemId) = IIF(@A < @B, @A, @B) AND MAX(OrderDetailsItemId) = IIF(@A < @B, @B, @A), N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' rows')
FROM @Out WHERE Step = 7;

INSERT @Results
SELECT N'8. rolled back', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' test numbers left')
FROM dbo.OrderDetailsItems WHERE MbaReportNumber IN (@NA, @NC);

SELECT Step, Result, Detail FROM @Results;
