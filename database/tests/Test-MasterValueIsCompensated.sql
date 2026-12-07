/*
    MBA-895: a master value sent from the sensor graph is already after the offset.   Writes and rolls back.

    The graph shows the master's reading after its certificate offset (Nofar, Jira 38484). Saved
    with MasterValueIsCompensated = 1, it must come back as its own "master after offset", from the
    read procedure and from the live procedure alike, and must not be offset a second time. A
    value typed over it is a raw reading again (Jira 38657).

    Fixture, inside a rolled-back transaction, on a humidity device with no rows of its own:
      temperature master 31-77 (temperature certificate)
      humidity master    a live device with no certificate, given one triangle of points
                         (15, 20) +0.5   (35, 20) +1.0   (25, 80) -1.0
      C1 °C 25.0 on 31-77, sent (flag true)
      C2 °C 25.0 on 31-77, raw (no flag)
      C3 RH 40.0 on the humidity master, raw, paired with C4
      C4 °C 25.0 on 31-77, sent              -> C3 is compensated at T = 25.0 exactly
      C5 RH 40.0 on the humidity master, sent
      C6 no MasterValue, flag true           -> stored 0
      C7 °C on 31-77, 10 above its certificate's top, sent

    Expected:
      1  C1: after offset = 25.0, source sent-after-offset, method none, flag 1 (read and stored)
      2  C2: compensated by 31-77's curve as before, flag 0
      3  C3: compensated at its pair's sent temperature, 25.0, not 25.0 offset again
      4  C5: RH sent value returned as it is
      5  C6: no value, so no flag
      6  the live procedure, given IsCompensated, answers like the read procedure for C1..C5
      7  re-saving C1 with the same value and no flag keeps the flag (the app re-sends every row)
      8  re-saving C1 with a new value and no flag clears it, and the value is compensated
      9  an explicit flag on re-save is stored as sent (C2 true, then false)
     10  V1 (the chamber diagram's save): a changed value clears the flag, an unchanged one keeps it
     11  rolled back
     12  C7: still the value itself, and still flagged beyond the certificate (read and live)
     13  a flagged row re-sent with another channel, master or unit and no flag: flag cleared
     Expected compensated values come from dbo.fnMasterValueAfterCorrection itself, so the test
     does not depend on 31-77's certificate being non-zero at 25 and 26 (review of PR #99).

    Run (local copy of STAGE, or STAGE):
        Invoke-CalibratorStageLocalSqlFile.ps1 -Path database\tests\Test-MasterValueIsCompensated.sql
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @UserEmail NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email IS NOT NULL ORDER BY ID);

DECLARE @ItemId INT, @DetailId INT;
SELECT TOP 1 @ItemId = i.OrderDetailsItemId, @DetailId = i.OrderDetailId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE od.SecondaryCategoryId = 5
  AND ISNULL(i.IsDeleted, 0) = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                  WHERE p.OrderDetailsItemId = i.OrderDetailsItemId AND p.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationEnvironmentalConditions AS e
                  WHERE e.OrderDetailsItemId = i.OrderDetailsItemId AND e.IsDeleted = 0)
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @TMaster INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE LTRIM(RTRIM(MabaID)) = N'31-77' AND IsDeleted = 0);
DECLARE @HMaster INT, @HMaba NVARCHAR(50);
SELECT TOP (1) @HMaster = md.ID, @HMaba = LTRIM(RTRIM(md.MabaID))
FROM dbo.MeasurementDevices AS md
WHERE md.IsDeleted = 0
  AND NULLIF(LTRIM(RTRIM(md.MabaID)), N'') IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS c WHERE c.MeasurementDevicesId = md.ID)
  AND (SELECT COUNT(*) FROM dbo.MeasurementDevices AS o
       WHERE LTRIM(RTRIM(o.MabaID)) = LTRIM(RTRIM(md.MabaID)) AND o.IsDeleted = 0) = 1
ORDER BY md.ID;
DECLARE @TempUnit INT = (SELECT TOP 1 MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                         WHERE LTRIM(RTRIM(ShortNameEn)) = N'°C' AND ISNULL(IsDeleted, 0) = 0);
DECLARE @RhUnit   INT = (SELECT TOP 1 MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                         WHERE LTRIM(RTRIM(ShortNameEn)) = N'%RH' AND ISNULL(IsDeleted, 0) = 0);

IF @ItemId IS NULL OR @TMaster IS NULL OR @HMaster IS NULL OR @TempUnit IS NULL OR @RhUnit IS NULL
BEGIN
    SELECT N'all' AS Step, N'SKIP' AS Result,
           CONCAT(N'fixture missing: item ', @ItemId, N', 31-77 ', @TMaster, N', humidity master ', @HMaster,
                  N', °C ', @TempUnit, N', %RH ', @RhUnit) AS Detail;
    RETURN;
END;

DECLARE @Results TABLE (Step NVARCHAR(120), Result NVARCHAR(10), Detail NVARCHAR(300));

DECLARE @CId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'°C' ORDER BY ID);
DECLARE @Exp25 DECIMAL(18,6) = (SELECT CorrectedExact FROM dbo.fnMasterValueAfterCorrection(@TMaster, 25.0, @CId));
DECLARE @Exp26 DECIMAL(18,6) = (SELECT CorrectedExact FROM dbo.fnMasterValueAfterCorrection(@TMaster, 26.0, @CId));
DECLARE @Beyond DECIMAL(18,6) = (SELECT CertificateTop FROM dbo.fnMasterValueAfterCorrection(@TMaster, 25.0, @CId)) + 10;

CREATE TABLE #Result (Placeholder BIT NULL);
DECLARE @Columns NVARCHAR(MAX) = (
    SELECT STRING_AGG(CONVERT(NVARCHAR(MAX), QUOTENAME(name) + N' ' + system_type_name + N' NULL'), N', ')
           WITHIN GROUP (ORDER BY column_ordinal)
    FROM sys.dm_exec_describe_first_result_set(
            N'EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = 1, @OrderDetailsItemId = 1', NULL, 0));
EXEC (N'ALTER TABLE #Result ADD ' + @Columns + N';');
ALTER TABLE #Result DROP COLUMN Placeholder;

CREATE TABLE #Live ([Key] NVARCHAR(200), MeasurementDevicesId INT, IsHumidity BIT, Deviation DECIMAL(18,6),
                    MasterValueAfterCorrection DECIMAL(18,6), MasterValueAfterCorrectionExact DECIMAL(18,6),
                    BeyondCertificateRange BIT, DeviationExtrapolated BIT, MasterHasCorrectionForQuantity BIT,
                    CompensationSource NVARCHAR(40), CompensationMethod NVARCHAR(40), HumidityTemperatureInput DECIMAL(18,6));

DECLARE @P1 UNIQUEIDENTIFIER = NEWID();
DECLARE @Row NVARCHAR(200) = N'{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,';
DECLARE @Data NVARCHAR(MAX) = CONCAT(N'[{"OrderDetailsItemId":', @ItemId, N',"Points":[',
    @Row, N'"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":81,"MeasuredValueUnitId":', @TempUnit, N',"MasterValueIsCompensated":true},',
    @Row, N'"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":82,"MeasuredValueUnitId":', @TempUnit, N'},',
    @Row, N'"SensorMeasurementDeviceId":', @HMaster, N',"MasterValue":40.0,"ChannelNumber":83,"MeasuredValueUnitId":', @RhUnit,   N',"PairId":"', @P1, N'"},',
    @Row, N'"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":84,"MeasuredValueUnitId":', @TempUnit, N',"PairId":"', @P1, N'","MasterValueIsCompensated":true},',
    @Row, N'"SensorMeasurementDeviceId":', @HMaster, N',"MasterValue":40.0,"ChannelNumber":85,"MeasuredValueUnitId":', @RhUnit,   N',"MasterValueIsCompensated":true},',
    @Row, N'"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":null,"ChannelNumber":86,"MeasuredValueUnitId":', @TempUnit, N',"MasterValueIsCompensated":true},',
    @Row, N'"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":', @Beyond, N',"ChannelNumber":87,"MeasuredValueUnitId":', @TempUnit, N',"MasterValueIsCompensated":true}]}]');
DECLARE @LiveData NVARCHAR(MAX) = CONCAT(N'[',
    N'{"Key":"P81","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":25.0,"IsCompensated":true},',
    N'{"Key":"P82","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":25.0},',
    N'{"Key":"P83","MabaID":"', @HMaba, N'","UnitId":', @RhUnit, N',"Reading":40.0,"PairId":"', @P1, N'"},',
    N'{"Key":"P84","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":25.0,"PairId":"', @P1, N'","IsCompensated":true},',
    N'{"Key":"P85","MabaID":"', @HMaba, N'","UnitId":', @RhUnit, N',"Reading":40.0,"IsCompensated":true},',
    N'{"Key":"P87","MabaID":"31-77","UnitId":', @TempUnit, N',"Reading":', @Beyond, N',"IsCompensated":true}]');

DECLARE @Captured TABLE (Ch NVARCHAR(40), Exact DECIMAL(38,10), Shown DECIMAL(38,10), Src NVARCHAR(40),
                         Method NVARCHAR(40), TempIn DECIMAL(18,6), Flag BIT, Beyond BIT);
DECLARE @CapturedLive TABLE (Ch NVARCHAR(40), Exact DECIMAL(38,10), Src NVARCHAR(40), Method NVARCHAR(40), TempIn DECIMAL(18,6), Beyond BIT);
DECLARE @Stored TABLE (Step NVARCHAR(20), Ch INT, Flag BIT, MasterValue DECIMAL(18,6));
DECLARE @AfterNew TABLE (Exact DECIMAL(38,10), Src NVARCHAR(40), Flag BIT);
DECLARE @C1Id INT, @C2Id INT, @Upd NVARCHAR(MAX);

BEGIN TRAN;

/* a humidity points certificate for the humidity master */
DECLARE @HSet TABLE (Id INT);
INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, ConditionMeasurementId, CorrectionMethodId, CorVersion, SourceSystem)
OUTPUT inserted.DeviceCorrectionSetId INTO @HSet
SELECT @HMaster,
       (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID),
       (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID),
       2, 1, N'Manual';
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference, Reading)
SELECT s.Id, v.T, v.H, v.R FROM @HSet AS s
CROSS JOIN (VALUES (15, 20, 20.5), (35, 20, 21.0), (25, 80, 79.0)) AS v (T, H, R);

EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;

INSERT @Stored SELECT N'save', ChannelNumber, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0;

INSERT INTO #Result
EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = @DetailId, @OrderDetailsItemId = @ItemId;
INSERT INTO @Captured
SELECT ChannelNumber, MasterValueAfterCorrectionExact, MasterValueAfterCorrection, CompensationSource,
       CompensationMethod, HumidityTemperatureInput, MasterValueIsCompensated, BeyondCertificateRange
FROM #Result WHERE ChannelNumber IN (N'P81', N'P82', N'P83', N'P84', N'P85', N'P86', N'P87');

INSERT INTO #Live EXEC dbo.GetMasterValuesAfterCorrection @Data = @LiveData;
INSERT INTO @CapturedLive SELECT [Key], MasterValueAfterCorrectionExact, CompensationSource, CompensationMethod, HumidityTemperatureInput, BeyondCertificateRange FROM #Live;

SELECT @C1Id = MeasurmentPointsToOrderDetailsItemId FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND ChannelNumber = 81 AND IsDeleted = 0;
SELECT @C2Id = MeasurmentPointsToOrderDetailsItemId FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND ChannelNumber = 82 AND IsDeleted = 0;

/* 7: the app re-sends C1 unchanged, without the flag */
SET @Upd = CONCAT(N'[{"OrderDetailsItemId":', @ItemId, N',"Points":[', @Row, N'"MeasurmentPointsToOrderDetailsItemId":', @C1Id,
                  N',"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":81,"MeasuredValueUnitId":', @TempUnit, N'}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Upd;
INSERT @Stored SELECT N'resave', 81, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @C1Id;

/* 8: the calibrator types 26.0 over it */
SET @Upd = REPLACE(@Upd, N'"MasterValue":25.0', N'"MasterValue":26.0');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Upd;
INSERT @Stored SELECT N'typed', 81, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @C1Id;
DELETE #Result;
INSERT INTO #Result
EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = @DetailId, @OrderDetailsItemId = @ItemId;
INSERT @AfterNew SELECT MasterValueAfterCorrectionExact, CompensationSource, MasterValueIsCompensated
FROM #Result WHERE ChannelNumber = N'P81';

/* 9: an explicit flag on C2, true then false */
SET @Upd = CONCAT(N'[{"OrderDetailsItemId":', @ItemId, N',"Points":[', @Row, N'"MeasurmentPointsToOrderDetailsItemId":', @C2Id,
                  N',"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":82,"MeasuredValueUnitId":', @TempUnit,
                  N',"MasterValueIsCompensated":true}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Upd;
INSERT @Stored SELECT N'explicit-true', 82, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @C2Id;
SET @Upd = REPLACE(@Upd, N'"MasterValueIsCompensated":true', N'"MasterValueIsCompensated":false');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Upd;
INSERT @Stored SELECT N'explicit-false', 82, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @C2Id;

/* 13: flag C2 again, then re-send it without the flag on another channel, master or unit */
DECLARE @Base NVARCHAR(MAX) = CONCAT(N'[{"OrderDetailsItemId":', @ItemId, N',"Points":[', @Row, N'"MeasurmentPointsToOrderDetailsItemId":', @C2Id,
                  N',"SensorMeasurementDeviceId":', @TMaster, N',"MasterValue":25.0,"ChannelNumber":82,"MasterValueUnitId":', @TempUnit,
                  N',"MeasuredValueUnitId":', @TempUnit, N'{flag}}]}]');
DECLARE @Variant TABLE (Name NVARCHAR(20), Json NVARCHAR(MAX));
INSERT @Variant VALUES
    (N'channel', REPLACE(@Base, N'"ChannelNumber":82', N'"ChannelNumber":88')),
    (N'master',  REPLACE(@Base, CONCAT(N'"SensorMeasurementDeviceId":', @TMaster), CONCAT(N'"SensorMeasurementDeviceId":', @HMaster))),
    (N'unit',    REPLACE(@Base, CONCAT(N'"MasterValueUnitId":', @TempUnit), CONCAT(N'"MasterValueUnitId":', @RhUnit)));
DECLARE @VName NVARCHAR(20), @VJson NVARCHAR(MAX), @Flagged NVARCHAR(MAX) = REPLACE(@Base, N'{flag}', N',"MasterValueIsCompensated":true');
DECLARE v CURSOR LOCAL FAST_FORWARD FOR SELECT Name, REPLACE(Json, N'{flag}', N'') FROM @Variant;
OPEN v; FETCH NEXT FROM v INTO @VName, @VJson;
WHILE @@FETCH_STATUS = 0
BEGIN
    EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Flagged;
    EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @VJson;
    INSERT @Stored SELECT CONCAT(N'moved-', @VName), 82, MasterValueIsCompensated, MasterValue
    FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @C2Id;
    FETCH NEXT FROM v INTO @VName, @VJson;
END;
CLOSE v; DEALLOCATE v;

/* 10: V1, which the chamber diagram saves through. C4 is flagged; move its position (value
   unchanged), then change its value. V1 soft-deletes the item's rows it is not sent - fine here. */
DECLARE @V1 NVARCHAR(MAX) = CONCAT(N'{"OrderDetailsItemId":"', @ItemId, N'","Points":[{"MeasurmentPointName":"T1",',
    N'"MeasurmentPointCoordX":"5","MeasurmentPointCoordY":"5","SensorMeasurementDeviceId":"', @TMaster,
    N'","ChannelNumber":84,"MasterValue":25.0,"MeasuredValueUnitId":', @TempUnit, N'}]}');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItems @LoggedInUserEmail = @UserEmail, @Data = @V1;
INSERT @Stored SELECT N'v1-moved', 84, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND ChannelNumber = 84 AND IsDeleted = 0;
SET @V1 = REPLACE(@V1, N'"MasterValue":25.0', N'"MasterValue":27.0');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItems @LoggedInUserEmail = @UserEmail, @Data = @V1;
INSERT @Stored SELECT N'v1-changed', 84, MasterValueIsCompensated, MasterValue
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND ChannelNumber = 84 AND IsDeleted = 0;

ROLLBACK;

INSERT INTO @Results
SELECT N'1. sent °C value: returned as its own value after offset',
       IIF(COUNT(*) = 1 AND MAX(c.Exact) = 25.0 AND MAX(c.Shown) = 25.0 AND MAX(c.Src) = N'sent-after-offset'
           AND MAX(c.Method) = N'none' AND MAX(CAST(c.Flag AS INT)) = 1
           AND (SELECT Flag FROM @Stored WHERE Step = N'save' AND Ch = 81) = 1, N'PASS', N'FAIL'),
       CONCAT(N'after offset [', MAX(c.Exact), N'] source ', MAX(c.Src), N' flag ', MAX(CAST(c.Flag AS INT)))
FROM @Captured AS c WHERE c.Ch = N'P81';

INSERT INTO @Results
SELECT N'2. raw °C value: compensated by the curve as before',
       IIF(COUNT(*) = 1 AND MAX(Exact) = @Exp25 AND MAX(Src) = N'curve'
           AND MAX(CAST(Flag AS INT)) = 0, N'PASS', N'FAIL'),
       CONCAT(N'expected ', @Exp25, N' got [', MAX(Exact), N'] source ', MAX(Src), N' flag ', MAX(CAST(Flag AS INT)))
FROM @Captured WHERE Ch = N'P82';

INSERT INTO @Results
SELECT N'3. RH row: compensated at its pair''s sent temperature, as it is',
       IIF(COUNT(*) = 1 AND MAX(TempIn) = 25.0 AND MAX(Exact) IS NOT NULL AND MAX(Src) = N'points', N'PASS', N'FAIL'),
       CONCAT(N'temperature in ', MAX(TempIn), N' after offset [', MAX(Exact), N'] source ', MAX(Src))
FROM @Captured WHERE Ch = N'P83';

INSERT INTO @Results
SELECT N'4. sent RH value: returned as it is',
       IIF(COUNT(*) = 1 AND MAX(Exact) = 40.0 AND MAX(Src) = N'sent-after-offset', N'PASS', N'FAIL'),
       CONCAT(N'after offset [', MAX(Exact), N'] source ', MAX(Src))
FROM @Captured WHERE Ch = N'P85';

INSERT INTO @Results
SELECT N'5. no value: no flag',
       IIF(COUNT(*) = 1 AND MAX(CAST(Flag AS INT)) = 0 AND MAX(MasterValue) IS NULL, N'PASS', N'FAIL'),
       CONCAT(N'stored flag ', MAX(CAST(Flag AS INT)))
FROM @Stored WHERE Step = N'save' AND Ch = 86;

INSERT INTO @Results
SELECT N'6. live procedure = read procedure, row ' + s.Ch,
       IIF(l.Ch IS NOT NULL
           AND (s.Exact = l.Exact OR (s.Exact IS NULL AND l.Exact IS NULL))
           AND ISNULL(s.Src, N'') = ISNULL(l.Src, N'')
           AND ISNULL(s.Method, N'') = ISNULL(l.Method, N'')
           AND (s.TempIn = l.TempIn OR (s.TempIn IS NULL AND l.TempIn IS NULL)), N'PASS', N'FAIL'),
       CONCAT(N'read [', s.Exact, N' ', s.Src, N'] live [', l.Exact, N' ', l.Src, N']')
FROM @Captured AS s
LEFT JOIN @CapturedLive AS l ON l.Ch = s.Ch
WHERE s.Ch IN (N'P81', N'P82', N'P83', N'P84', N'P85', N'P87');

INSERT INTO @Results
SELECT N'7. re-saved unchanged without the flag: flag kept',
       IIF(COUNT(*) = 1 AND MAX(CAST(Flag AS INT)) = 1, N'PASS', N'FAIL'), CONCAT(N'flag ', MAX(CAST(Flag AS INT)))
FROM @Stored WHERE Step = N'resave';

INSERT INTO @Results
SELECT N'8. new value typed over it: flag cleared, value compensated',
       IIF((SELECT Flag FROM @Stored WHERE Step = N'typed') = 0
           AND (SELECT COUNT(*) FROM @AfterNew WHERE Flag = 0 AND Src = N'curve' AND Exact = @Exp26) = 1,
           N'PASS', N'FAIL'),
       (SELECT CONCAT(N'flag ', CAST(Flag AS INT), N' after offset [', Exact, N'] source ', Src) FROM @AfterNew);

INSERT INTO @Results
SELECT N'9. explicit flag stored as sent',
       IIF((SELECT Flag FROM @Stored WHERE Step = N'explicit-true') = 1
           AND (SELECT Flag FROM @Stored WHERE Step = N'explicit-false') = 0, N'PASS', N'FAIL'),
       CONCAT(N'true -> ', (SELECT CAST(Flag AS INT) FROM @Stored WHERE Step = N'explicit-true'),
              N', false -> ', (SELECT CAST(Flag AS INT) FROM @Stored WHERE Step = N'explicit-false'));

INSERT INTO @Results
SELECT N'10. V1: moved keeps the flag, changed value clears it',
       IIF((SELECT Flag FROM @Stored WHERE Step = N'v1-moved') = 1
           AND (SELECT Flag FROM @Stored WHERE Step = N'v1-changed') = 0
           AND (SELECT MasterValue FROM @Stored WHERE Step = N'v1-changed') = 27.0, N'PASS', N'FAIL'),
       CONCAT(N'moved -> ', (SELECT CAST(Flag AS INT) FROM @Stored WHERE Step = N'v1-moved'),
              N', changed -> ', (SELECT CAST(Flag AS INT) FROM @Stored WHERE Step = N'v1-changed'));

INSERT INTO @Results
SELECT N'12. sent value past the certificate: value as is, still beyond the certificate',
       IIF(s.Exact = @Beyond AND s.Beyond = 1 AND s.Src = N'sent-after-offset'
           AND l.Exact = @Beyond AND l.Beyond = 1, N'PASS', N'FAIL'),
       CONCAT(N'sent ', @Beyond, N' read [', s.Exact, N' beyond ', CAST(s.Beyond AS INT), N'] live [', l.Exact, N' beyond ', CAST(l.Beyond AS INT), N']')
FROM @Captured AS s LEFT JOIN @CapturedLive AS l ON l.Ch = s.Ch
WHERE s.Ch = N'P87';

INSERT INTO @Results
SELECT N'13. re-sent on another ' + SUBSTRING(Step, 7, 20) + N' without the flag: cleared',
       IIF(Flag = 0, N'PASS', N'FAIL'), CONCAT(N'flag ', CAST(Flag AS INT))
FROM @Stored WHERE Step LIKE N'moved-%';

INSERT INTO @Results
SELECT N'11. rolled back', IIF(COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' rows left on item ', @ItemId)
FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0;

DROP TABLE #Result;
DROP TABLE #Live;
SELECT Step, Result, Detail FROM @Results;
