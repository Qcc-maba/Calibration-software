/*
    MBA-1118: dbo.CompensateMasterReadings gives an imported file the sensors table's numbers.
    Writes a humidity certificate inside a transaction and rolls it back.

    The procedure must answer exactly as dbo.GetMasterValuesAfterCorrection (the sensors table)
    for the same master, reading and pair, while doing the work once per distinct value.

    Fixture, inside a rolled-back transaction:
      temperature master 31-77 (its own temperature certificate)
      humidity master    a live device with no certificate, given one triangle of points
                         (15, 20) +0.5   (35, 20) +1.0   (25, 80) -1.0

    Expected:
      1  temperature samples = fnMasterValueAfterCorrection, the same reading twice = one answer
      2  RH paired with a 31-77 temperature = GetMasterValuesAfterCorrection for the same pair
      3  RH whose pair key holds two temperatures: no temperature, no value (not guessed)
      4  RH with no pair key: no temperature, no value
      5  unknown MABA number: no device, no value, no certificate flag
      6  null reading: no value
      7  temperature sample on the humidity-only master: no value, HasCertificate 0;
         its RH: HasCertificate 1
      8  a temperature past the certificate's top is flagged OutOfRange, as the sensors table does
      9  bad input refused: Q not T/RH, repeated K
     10  rolled back
     11  (when the local copy has it) 30-1161 at 26.05 / 31.25 = GetMasterValuesAfterCorrection,
         the ticket's example
     12  a pair key with the same temperature reading twice still pairs (one temperature)
     13  a reading in exponent form (1e-7) does not fail the call
     14  (when the copy has merged devices) an old %RH number such as 30-1000-2 answers for RH
         and gives no device when read as temperature

    Run (local CalibratorStageTest):
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-CompensateMasterReadings.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @TMaster INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE LTRIM(RTRIM(MabaID)) = N'31-77' AND IsDeleted = 0);
DECLARE @HMaster INT, @HMaba NVARCHAR(50);
SELECT TOP (1) @HMaster = md.ID, @HMaba = LTRIM(RTRIM(md.MabaID))
FROM dbo.MeasurementDevices AS md
WHERE md.IsDeleted = 0
  AND NULLIF(LTRIM(RTRIM(md.MabaID)), N'') IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS c WHERE c.MeasurementDevicesId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r WHERE r.LegacyMabaID = md.MabaID)
  AND (SELECT COUNT(*) FROM dbo.MeasurementDevices AS o
       WHERE LTRIM(RTRIM(o.MabaID)) = LTRIM(RTRIM(md.MabaID)) AND o.IsDeleted = 0) = 1
ORDER BY md.ID;
DECLARE @TempUnit INT = (SELECT TOP 1 MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                         WHERE LTRIM(RTRIM(ShortNameEn)) = NCHAR(176) + N'C' AND ISNULL(IsDeleted, 0) = 0);
DECLARE @RhUnit   INT = (SELECT TOP 1 MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                         WHERE LTRIM(RTRIM(ShortNameEn)) = N'%RH' AND ISNULL(IsDeleted, 0) = 0);

/* 31-77 needs a current temperature certificate, or the expected values below are NULL and the
   JSON built from them is broken (review of #154) */
IF @TMaster IS NULL OR @HMaster IS NULL OR @TempUnit IS NULL OR @RhUnit IS NULL
   OR NOT EXISTS (SELECT 1 FROM dbo.fnMasterValueAfterCorrection(@TMaster, 25.0,
                     (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID))
                  WHERE CorrectedExact IS NOT NULL AND CertificateTop IS NOT NULL)
BEGIN
    SELECT N'all' AS Step, N'SKIP' AS Result,
           CONCAT(N'fixture missing: 31-77 ', @TMaster, N' (with a temperature certificate), humidity master ', @HMaster,
                  N', degC unit ', @TempUnit, N', RH unit ', @RhUnit) AS Detail;
    RETURN;
END;

DECLARE @Results TABLE (Step NVARCHAR(120), Result NVARCHAR(10), Detail NVARCHAR(400));
DECLARE @CId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @Exp25 DECIMAL(18,6) = (SELECT CorrectedExact FROM dbo.fnMasterValueAfterCorrection(@TMaster, 25.0, @CId));
DECLARE @Exp26 DECIMAL(18,6) = (SELECT CorrectedExact FROM dbo.fnMasterValueAfterCorrection(@TMaster, 26.0, @CId));
DECLARE @Beyond DECIMAL(18,6) = (SELECT CertificateTop FROM dbo.fnMasterValueAfterCorrection(@TMaster, 25.0, @CId)) + 10;

CREATE TABLE #Out (K INT, MeasurementDevicesId INT, IsHumidity BIT, HasCertificate BIT, Value DECIMAL(18,6),
                   OutOfRange BIT, Extrapolated BIT, TemperatureUsed DECIMAL(18,6));
CREATE TABLE #Live ([Key] NVARCHAR(200), MeasurementDevicesId INT, IsHumidity BIT, Deviation DECIMAL(18,6),
                    MasterValueAfterCorrection DECIMAL(18,6), MasterValueAfterCorrectionExact DECIMAL(18,6),
                    BeyondCertificateRange BIT, DeviationExtrapolated BIT, MasterHasCorrectionForQuantity BIT,
                    CompensationSource NVARCHAR(40), CompensationMethod NVARCHAR(40), HumidityTemperatureInput DECIMAL(18,6));
DECLARE @Errors TABLE (Step NVARCHAR(20), Msg NVARCHAR(400));

DECLARE @P1 UNIQUEIDENTIFIER = NEWID();
DECLARE @Data NVARCHAR(MAX) = CONCAT(N'[',
    N'{"K":1,"M":"31-77","Q":"T","R":25.0},',
    N'{"K":2,"M":"31-77","Q":"T","R":26.0},',
    N'{"K":3,"M":"31-77","Q":"T","R":25.0},',
    /* a pair: temperature 25.0 on 31-77, RH 40 on the humidity master */
    N'{"K":4,"M":"31-77","Q":"T","R":25.0,"P":"a"},',
    N'{"K":5,"M":"', @HMaba, N'","Q":"RH","R":40.0,"P":"a"},',
    /* a key with two temperatures */
    N'{"K":6,"M":"31-77","Q":"T","R":25.0,"P":"b"},',
    N'{"K":7,"M":"31-77","Q":"T","R":26.0,"P":"b"},',
    N'{"K":8,"M":"', @HMaba, N'","Q":"RH","R":40.0,"P":"b"},',
    /* no pair */
    N'{"K":9,"M":"', @HMaba, N'","Q":"RH","R":40.0},',
    N'{"K":10,"M":"no-such-maba-1118","Q":"T","R":25.0},',
    N'{"K":11,"M":"31-77","Q":"T","R":null},',
    N'{"K":12,"M":"', @HMaba, N'","Q":"T","R":25.0},',
    N'{"K":13,"M":"31-77","Q":"T","R":', @Beyond, N'},',
    /* the same temperature twice on one key */
    N'{"K":14,"M":"31-77","Q":"T","R":25.0,"P":"c"},',
    N'{"K":15,"M":"31-77","Q":"T","R":25.0,"P":"c"},',
    N'{"K":16,"M":"', @HMaba, N'","Q":"RH","R":40.0,"P":"c"},',
    /* exponent form, as JSON.stringify writes 0.0000001 */
    N'{"K":17,"M":"31-77","Q":"T","R":1e-7},',
    /* an old %RH number of a merged device, read in each quantity */
    N'{"K":18,"M":"30-1000-2","Q":"T","R":25.0},',
    N'{"K":19,"M":"30-1000-2","Q":"RH","R":40.0}]');
DECLARE @LiveData NVARCHAR(MAX) = CONCAT(N'[',
    N'{"Key":"T","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":25.0,"PairId":"', @P1, N'"},',
    N'{"Key":"H","MabaID":"', @HMaba, N'","UnitId":', @RhUnit, N',"Reading":40.0,"PairId":"', @P1, N'"},',
    N'{"Key":"B","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":', @Beyond, N'}]');

BEGIN TRAN;

DECLARE @HSet TABLE (Id INT);
INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, ConditionMeasurementId, CorrectionMethodId, CorVersion, SourceSystem)
OUTPUT inserted.DeviceCorrectionSetId INTO @HSet
SELECT @HMaster,
       (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID),
       @CId, 2, 1, N'Manual';
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference, Reading)
SELECT s.Id, v.T, v.H, v.R FROM @HSet AS s
CROSS JOIN (VALUES (15, 20, 20.5), (35, 20, 21.0), (25, 80, 79.0)) AS v (T, H, R);

INSERT INTO #Out EXEC dbo.CompensateMasterReadings @Data = @Data;
INSERT INTO #Live EXEC dbo.GetMasterValuesAfterCorrection @Data = @LiveData;

/* temp tables are rolled back with the fixture; table variables are not, so the answers wait there */
DECLARE @OutKeep TABLE (K INT, MeasurementDevicesId INT, IsHumidity BIT, HasCertificate BIT, Value DECIMAL(18,6),
                        OutOfRange BIT, Extrapolated BIT, TemperatureUsed DECIMAL(18,6));
DECLARE @LiveKeep TABLE ([Key] NVARCHAR(200), MeasurementDevicesId INT, IsHumidity BIT, Deviation DECIMAL(18,6),
                         MasterValueAfterCorrection DECIMAL(18,6), MasterValueAfterCorrectionExact DECIMAL(18,6),
                         BeyondCertificateRange BIT, DeviationExtrapolated BIT, MasterHasCorrectionForQuantity BIT,
                         CompensationSource NVARCHAR(40), CompensationMethod NVARCHAR(40), HumidityTemperatureInput DECIMAL(18,6));
INSERT INTO @OutKeep SELECT * FROM #Out;
INSERT INTO @LiveKeep SELECT * FROM #Live;

ROLLBACK;

INSERT INTO #Out SELECT * FROM @OutKeep;
INSERT INTO #Live SELECT * FROM @LiveKeep;

BEGIN TRY
    EXEC dbo.CompensateMasterReadings @Data = N'[{"K":1,"M":"31-77","Q":"X","R":25.0}]';
    INSERT @Errors VALUES (N'bad-q', NULL);
END TRY
BEGIN CATCH
    INSERT @Errors VALUES (N'bad-q', ERROR_MESSAGE());
END CATCH;
BEGIN TRY
    EXEC dbo.CompensateMasterReadings @Data = N'[{"K":1,"M":"31-77","Q":"T","R":25.0},{"K":1,"M":"31-77","Q":"T","R":26.0}]';
    INSERT @Errors VALUES (N'dup-k', NULL);
END TRY
BEGIN CATCH
    INSERT @Errors VALUES (N'dup-k', ERROR_MESSAGE());
END CATCH;

INSERT INTO @Results
SELECT N'1. temperature = fnMasterValueAfterCorrection, repeats answered alike',
       IIF((SELECT Value FROM #Out WHERE K = 1) = @Exp25 AND (SELECT Value FROM #Out WHERE K = 3) = @Exp25
           AND (SELECT Value FROM #Out WHERE K = 2) = @Exp26 AND (SELECT HasCertificate FROM #Out WHERE K = 1) = 1,
           N'PASS', N'FAIL'),
       CONCAT(N'25 -> ', (SELECT Value FROM #Out WHERE K = 1), N' / ', (SELECT Value FROM #Out WHERE K = 3),
              N' (expected ', @Exp25, N'), 26 -> ', (SELECT Value FROM #Out WHERE K = 2), N' (expected ', @Exp26, N')');

INSERT INTO @Results
SELECT N'2. paired RH = GetMasterValuesAfterCorrection',
       IIF(o.Value IS NOT NULL AND o.Value = l.MasterValueAfterCorrectionExact
           AND o.TemperatureUsed = l.HumidityTemperatureInput AND ot.Value = lt.MasterValueAfterCorrectionExact,
           N'PASS', N'FAIL'),
       CONCAT(N'RH ', o.Value, N' at ', o.TemperatureUsed, N'; sensors table ', l.MasterValueAfterCorrectionExact,
              N' at ', l.HumidityTemperatureInput)
FROM #Out AS o CROSS JOIN #Out AS ot CROSS JOIN #Live AS l CROSS JOIN #Live AS lt
WHERE o.K = 5 AND ot.K = 4 AND l.[Key] = N'H' AND lt.[Key] = N'T';

INSERT INTO @Results
SELECT N'3. two temperatures on one key: none taken',
       IIF(Value IS NULL AND TemperatureUsed IS NULL AND HasCertificate = 1, N'PASS', N'FAIL'),
       CONCAT(N'value ', Value, N', temperature ', TemperatureUsed)
FROM #Out WHERE K = 8;

INSERT INTO @Results
SELECT N'4. RH without a pair: no temperature, no value',
       IIF(Value IS NULL AND TemperatureUsed IS NULL, N'PASS', N'FAIL'),
       CONCAT(N'value ', Value, N', temperature ', TemperatureUsed)
FROM #Out WHERE K = 9;

INSERT INTO @Results
SELECT N'5. unknown MABA number',
       IIF(MeasurementDevicesId IS NULL AND Value IS NULL AND HasCertificate IS NULL, N'PASS', N'FAIL'),
       CONCAT(N'device ', MeasurementDevicesId, N', value ', Value)
FROM #Out WHERE K = 10;

INSERT INTO @Results
SELECT N'6. null reading', IIF(Value IS NULL AND MeasurementDevicesId = @TMaster, N'PASS', N'FAIL'),
       CONCAT(N'value ', Value)
FROM #Out WHERE K = 11;

INSERT INTO @Results
SELECT N'7. certificate per quantity on the humidity master',
       IIF(t.Value IS NULL AND t.HasCertificate = 0 AND h.HasCertificate = 1, N'PASS', N'FAIL'),
       CONCAT(N'T value ', t.Value, N' has ', CAST(t.HasCertificate AS INT), N'; RH has ', CAST(h.HasCertificate AS INT))
FROM #Out AS t CROSS JOIN #Out AS h
WHERE t.K = 12 AND h.K = 5;

INSERT INTO @Results
SELECT N'8. past the certificate top: OutOfRange as in the sensors table',
       IIF(o.OutOfRange = 1 AND l.BeyondCertificateRange = 1 AND o.Value = l.MasterValueAfterCorrectionExact, N'PASS', N'FAIL'),
       CONCAT(N'reading ', @Beyond, N' -> ', o.Value, N' out ', CAST(o.OutOfRange AS INT),
              N'; sensors table ', l.MasterValueAfterCorrectionExact, N' beyond ', CAST(l.BeyondCertificateRange AS INT))
FROM #Out AS o CROSS JOIN #Live AS l
WHERE o.K = 13 AND l.[Key] = N'B';

INSERT INTO @Results
SELECT N'9. refused: ' + Step, IIF(Msg IS NOT NULL, N'PASS', N'FAIL'), ISNULL(Msg, N'accepted')
FROM @Errors;

INSERT INTO @Results
SELECT N'10. rolled back', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' sets left on ', @HMaba)
FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @HMaster;

INSERT INTO @Results
SELECT N'12. the same temperature twice on one key still pairs',
       IIF(c.Value IS NOT NULL AND c.Value = a.Value AND c.TemperatureUsed = a.TemperatureUsed, N'PASS', N'FAIL'),
       CONCAT(N'RH ', c.Value, N' at ', c.TemperatureUsed, N'; single pair ', a.Value, N' at ', a.TemperatureUsed)
FROM #Out AS c CROSS JOIN #Out AS a
WHERE c.K = 16 AND a.K = 5;

INSERT INTO @Results
SELECT N'13. exponent-form reading accepted', IIF(COUNT(*) = 1 AND MAX(MeasurementDevicesId) = @TMaster, N'PASS', N'FAIL'),
       CONCAT(COUNT(*), N' row, value ', MAX(Value))
FROM #Out WHERE K = 17;

/* only a number that comes from a merged device's range: a copy where 30-1000-2 is still a device of
   its own answers for it in any quantity (review of #154) */
DECLARE @Merged INT = (SELECT MeasurementDevicesId FROM dbo.fnDeviceForMabaId(N'30-1000-2') WHERE ViaLegacyMabaID = 1);
INSERT INTO @Results
SELECT N'14. old %RH number: RH only',
       CASE WHEN @Merged IS NULL THEN N'SKIP'
            WHEN t.MeasurementDevicesId IS NULL AND t.Value IS NULL AND h.MeasurementDevicesId = @Merged THEN N'PASS'
            ELSE N'FAIL' END,
       CONCAT(N'as T: device ', t.MeasurementDevicesId, N'; as RH: device ', h.MeasurementDevicesId, N' (expected ', @Merged, N')')
FROM #Out AS t CROSS JOIN #Out AS h
WHERE t.K = 18 AND h.K = 19;

/* the ticket's example, when the copy holds 30-1161 with both certificates */
DECLARE @L1161 INT = (SELECT MeasurementDevicesId FROM dbo.fnDeviceForMabaId(N'30-1161'));
IF @L1161 IS NOT NULL
   AND EXISTS (SELECT 1 FROM dbo.fnCurrentDeviceCorrectionSet(@L1161, @CId))
   AND EXISTS (SELECT 1 FROM dbo.fnCurrentDeviceCorrectionSet(@L1161,
               (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID)))
BEGIN
    TRUNCATE TABLE #Out;
    TRUNCATE TABLE #Live;
    INSERT INTO #Out EXEC dbo.CompensateMasterReadings
        @Data = N'[{"K":1,"M":"30-1161","Q":"T","R":26.05,"P":"x"},{"K":2,"M":"30-1161","Q":"RH","R":31.25,"P":"x"}]';
    DECLARE @Live1161 NVARCHAR(MAX) = CONCAT(N'[',
        N'{"Key":"T","MabaID":"30-1161","UnitId":', @TempUnit, N',"Reading":26.05,"PairId":"', @P1, N'"},',
        N'{"Key":"H","MabaID":"30-1161","UnitId":', @RhUnit, N',"Reading":31.25,"PairId":"', @P1, N'"}]');
    INSERT INTO #Live EXEC dbo.GetMasterValuesAfterCorrection @Data = @Live1161;

    INSERT INTO @Results
    SELECT N'11. 30-1161 (ticket example) = sensors table',
           IIF(t.Value = lt.MasterValueAfterCorrectionExact AND h.Value = lh.MasterValueAfterCorrectionExact, N'PASS', N'FAIL'),
           CONCAT(N'T 26.05 -> ', t.Value, N' (', lt.MasterValueAfterCorrectionExact, N'), RH 31.25 -> ', h.Value,
                  N' (', lh.MasterValueAfterCorrectionExact, N')')
    FROM #Out AS t CROSS JOIN #Out AS h CROSS JOIN #Live AS lt CROSS JOIN #Live AS lh
    WHERE t.K = 1 AND h.K = 2 AND lt.[Key] = N'T' AND lh.[Key] = N'H';
END
ELSE
    INSERT INTO @Results VALUES (N'11. 30-1161 (ticket example)', N'SKIP', N'30-1161 or its certificates not on this copy');

DROP TABLE #Out;
DROP TABLE #Live;
SELECT Step, Result, Detail FROM @Results;
