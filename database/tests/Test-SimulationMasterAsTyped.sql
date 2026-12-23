/*
    MBA-819: a Simulation master is used as typed, decided from the line's category.   Writes and rolls back.

    Nofar, Jira 39292: a Simulation master is not corrected for now (its correction would come from the
    Electronics certificate, which no system holds yet), and a master with no correction does not hold the
    line back. The read procedures decide it from the line's category on every read; nothing is stored.

    Fixture, inside a rolled-back transaction, on an item with no rows of its own:
      a master whose °C certificate changes the reading (the correction at 100 is not 100)
      a master with no certificate at all
      S1 °C 100.0 on the certified master, no flag
      S2 °C 100.0 on the uncertified master, no flag

    Expected:
      1  Simulation (category 7): S1 after offset = 100.0 as typed, source simulation-as-typed, method none,
         stored flag 0 - in GetCalibrationValuesForOrderDetailItem and the Many variant alike
      2  Simulation: S2 after offset = 100.0 (a master with no correction does not block the line)
      3  moved off Simulation (category 1): S1 is corrected by its certificate again, S2 has no value
      4  rolled back: no rows left, and the line's category as it was before (NULL included)
      5  Simulation: BeyondCertificateRange, DeviationExtrapolated, CertificateTop and LastCalibratedPoint are NULL on
         both rows, in both procedures - while S1's master does have a certificate top as Sensors
      0  all 8 expected rows came back (2 phases x 2 procedures x 2 rows), so a missing one fails

    Run (local copy of STAGE, or STAGE):
        Invoke-CalibratorStageLocalSqlFile.ps1 -Path database\tests\Test-SimulationMasterAsTyped.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Simulation INT = 7, @Sensors INT = 1;
DECLARE @CId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @TempUnit INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                         WHERE LTRIM(RTRIM(ShortNameEn)) = NCHAR(176) + N'C' AND ISNULL(IsDeleted, 0) = 0);

DECLARE @ItemId INT, @DetailId INT;
SELECT TOP (1) @ItemId = i.OrderDetailsItemId, @DetailId = i.OrderDetailId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE ISNULL(i.IsDeleted, 0) = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                  WHERE p.OrderDetailsItemId = i.OrderDetailsItemId AND p.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationEnvironmentalConditions AS e
                  WHERE e.OrderDetailsItemId = i.OrderDetailsItemId AND e.IsDeleted = 0)
ORDER BY i.OrderDetailsItemId DESC;

/* a certified master whose correction at 100 °C really changes the reading */
DECLARE @Certified INT, @Corrected DECIMAL(18,6);
SELECT TOP (1) @Certified = md.ID, @Corrected = c.CorrectedExact
FROM dbo.MeasurementDevices AS md
CROSS APPLY dbo.fnMasterValueAfterCorrection(md.ID, 100.0, @CId) AS c
WHERE md.IsDeleted = 0 AND c.CorrectedExact IS NOT NULL AND c.CorrectedExact <> 100.0
ORDER BY md.ID;

DECLARE @Uncertified INT = (SELECT TOP (1) md.ID FROM dbo.MeasurementDevices AS md
                            WHERE md.IsDeleted = 0
                              AND NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS c WHERE c.MeasurementDevicesId = md.ID)
                            ORDER BY md.ID);

IF @ItemId IS NULL OR @Certified IS NULL OR @Uncertified IS NULL OR @CId IS NULL OR @TempUnit IS NULL
BEGIN
    SELECT N'all' AS Step, N'SKIP' AS Result,
           CONCAT(N'fixture missing: item ', @ItemId, N', certified ', @Certified, N', uncertified ', @Uncertified,
                  N', °C ', @CId, N'/', @TempUnit) AS Detail;
    RETURN;
END;

DECLARE @Results TABLE (Step NVARCHAR(120), Result NVARCHAR(10), Detail NVARCHAR(300));
DECLARE @Seen TABLE (Phase NVARCHAR(20), Source NVARCHAR(10), Ch NVARCHAR(30), Exact DECIMAL(38,10),
                     Src NVARCHAR(40), Method NVARCHAR(40), Flag BIT,
                     Beyond BIT, Extrapolated BIT, CertTop DECIMAL(38,10), LastPoint DECIMAL(38,10));

CREATE TABLE #One (Placeholder BIT NULL);
DECLARE @Columns NVARCHAR(MAX) = (
    SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(name) + N' ' + system_type_name + N' NULL'), N', ')
           WITHIN GROUP (ORDER BY column_ordinal)
    FROM sys.dm_exec_describe_first_result_set(
            N'EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = 1, @OrderDetailsItemId = 1', NULL, 0));
EXEC (N'ALTER TABLE #One ADD ' + @Columns + N';');
ALTER TABLE #One DROP COLUMN Placeholder;

CREATE TABLE #Many (Placeholder BIT NULL);
SET @Columns = (
    SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(name) + N' ' + system_type_name + N' NULL'), N', ')
           WITHIN GROUP (ORDER BY column_ordinal)
    FROM sys.dm_exec_describe_first_result_set(
            N'EXEC dbo.GetCalibrationValuesForManyOrderDetailItems @OrderDetailsItemIds = N''1''', NULL, 0));
EXEC (N'ALTER TABLE #Many ADD ' + @Columns + N';');
ALTER TABLE #Many DROP COLUMN Placeholder;

DECLARE @Ids NVARCHAR(20) = CAST(@ItemId AS NVARCHAR(20));
/* the line's own category, which may be NULL (ApplyPartFamilyCategories), to check the rollback against */
DECLARE @CategoryBefore INT = (SELECT SecondaryCategoryId FROM dbo.OrderDetails WHERE OrderDetailId = @DetailId);

BEGIN TRAN;

INSERT dbo.MeasurmentPointsToOrderDetailsItems
    (OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName, MeasurmentPointCoordX, MeasurmentPointCoordY,
     ChannelNumber, MasterValue, MasterValueUnitId, MeasuredValue, MeasuredValueUnitId)
VALUES (@ItemId, @Certified,   N'', 0, 0, 91, 100.0, @TempUnit, 100.2, @TempUnit),
       (@ItemId, @Uncertified, N'', 0, 0, 92, 100.0, @TempUnit, 100.2, @TempUnit);

DECLARE @Phase NVARCHAR(20), @Category INT;
DECLARE phases CURSOR LOCAL FAST_FORWARD FOR
    SELECT p, c FROM (VALUES (N'simulation', @Simulation), (N'sensors', @Sensors)) AS v (p, c);
OPEN phases;
FETCH NEXT FROM phases INTO @Phase, @Category;
WHILE @@FETCH_STATUS = 0
BEGIN
    UPDATE dbo.OrderDetails SET SecondaryCategoryId = @Category WHERE OrderDetailId = @DetailId;

    DELETE FROM #One;
    INSERT INTO #One EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = @DetailId, @OrderDetailsItemId = @ItemId;
    INSERT INTO @Seen SELECT @Phase, N'one', ChannelNumber, MasterValueAfterCorrectionExact, CompensationSource,
                             CompensationMethod, MasterValueIsCompensated,
                             BeyondCertificateRange, DeviationExtrapolated, CertificateTop, LastCalibratedPoint FROM #One;

    DELETE FROM #Many;
    INSERT INTO #Many EXEC dbo.GetCalibrationValuesForManyOrderDetailItems @OrderDetailsItemIds = @Ids;
    INSERT INTO @Seen SELECT @Phase, N'many', ChannelNumber, MasterValueAfterCorrectionExact, CompensationSource,
                             CompensationMethod, MasterValueIsCompensated,
                             BeyondCertificateRange, DeviationExtrapolated, CertificateTop, LastCalibratedPoint FROM #Many;

    FETCH NEXT FROM phases INTO @Phase, @Category;
END;
CLOSE phases;
DEALLOCATE phases;

ROLLBACK;

INSERT INTO @Results
SELECT N'1. Simulation: certified master used as typed (' + Source + N')',
       IIF(Exact = 100.0 AND Src = N'simulation-as-typed' AND Method = N'none' AND Flag = 0, N'PASS', N'FAIL'),
       CONCAT(N'after offset ', Exact, N' source ', Src, N' method ', Method, N' stored flag ', CAST(Flag AS INT))
FROM @Seen WHERE Phase = N'simulation' AND Ch = N'P91';

INSERT INTO @Results
SELECT N'2. Simulation: master with no certificate used as typed (' + Source + N')',
       IIF(Exact = 100.0 AND Src = N'simulation-as-typed' AND Flag = 0, N'PASS', N'FAIL'),
       CONCAT(N'after offset ', Exact, N' source ', Src)
FROM @Seen WHERE Phase = N'simulation' AND Ch = N'P92';

INSERT INTO @Results
SELECT N'3. moved off Simulation: ' + Ch + N' corrected again (' + Source + N')',
       IIF((Ch = N'P91' AND Exact = @Corrected AND Src = N'curve')
           OR (Ch = N'P92' AND Exact IS NULL AND ISNULL(Src, N'') <> N'simulation-as-typed'), N'PASS', N'FAIL'),
       CONCAT(N'after offset ', Exact, N' (certificate ', @Corrected, N') source ', Src)
FROM @Seen WHERE Phase = N'sensors';

INSERT INTO @Results
SELECT N'4. rolled back',
       IIF(COUNT(*) = 0
           AND EXISTS (SELECT (SELECT SecondaryCategoryId FROM dbo.OrderDetails WHERE OrderDetailId = @DetailId)
                       INTERSECT SELECT @CategoryBefore),
           N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' rows left on item ', @ItemId, N', category ',
              (SELECT SecondaryCategoryId FROM dbo.OrderDetails WHERE OrderDetailId = @DetailId),
              N' (was ', @CategoryBefore, N')')
FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0;

/* review of CS #163: a Simulation row is not judged against the certificate - all four coverage columns NULL. The
   certified master still has a certificate top once the line is moved to Sensors, so the NULLs are not just its
   having none. */
INSERT INTO @Results
SELECT N'5. Simulation: ' + Ch + N' certificate coverage columns NULL (' + Source + N')',
       IIF(Beyond IS NULL AND Extrapolated IS NULL AND CertTop IS NULL AND LastPoint IS NULL
           AND (Ch <> N'P91' OR EXISTS (SELECT 1 FROM @Seen AS s
                                        WHERE s.Phase = N'sensors' AND s.Ch = N'P91' AND s.Source = v.Source
                                          AND s.CertTop IS NOT NULL)),
           N'PASS', N'FAIL'),
       CONCAT(N'beyond ', CAST(Beyond AS INT), N' extrapolated ', CAST(Extrapolated AS INT), N' top ', CertTop,
              N' last point ', LastPoint, N' (as Sensors, top ',
              (SELECT s.CertTop FROM @Seen AS s WHERE s.Phase = N'sensors' AND s.Ch = v.Ch AND s.Source = v.Source), N')')
FROM @Seen AS v WHERE Phase = N'simulation';

/* every expected row came back: 2 phases x 2 procedures x P91/P92 - a missing one would only shorten the list */
INSERT INTO @Results
SELECT N'0. all 8 expected rows returned', IIF(COUNT(DISTINCT CONCAT(Phase, N'|', Source, N'|', Ch)) = 8, N'PASS', N'FAIL'),
       CONCAT(COUNT(DISTINCT CONCAT(Phase, N'|', Source, N'|', Ch)), N' of 8')
FROM @Seen WHERE Ch IN (N'P91', N'P92');

DROP TABLE #One;
DROP TABLE #Many;
SELECT Step, Result, Detail FROM @Results;
