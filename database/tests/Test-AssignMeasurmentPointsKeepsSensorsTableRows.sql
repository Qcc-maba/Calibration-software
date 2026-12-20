/*
    Test - the chamber save (dbo.AssignMeasurmentPointsToOrderDetailsItems) touches only the chamber
    diagram's rows, and keys placeholder points by name (MBA-1039)
    Run with Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest (or the STAGE runner).
    Needs database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql and the MBA-1039
    procedures: on a database without the column the batch does not compile (Msg 207), which is the
    answer there - no SKIPPED row can be returned for it (review of PR #146).
    Every scenario runs in its own transaction that is rolled back, so nothing is kept.

    Setup, per scenario: a device with two sensors-table rows as ...V2 writes them (PointSource 2, no
    name, (0,0), placeholder sensor, channel 99, different readings), one temperature-range row as
    dbo.SaveCalibrationFilterValueV2 writes it (PointSource 3, "200", channel 0) and one chamber
    point T1 on a real sensor. The placeholder sensor is NO_SENSOR, or on a server without it (PROD)
    a real sensor on channel 99 - the procedure treats both as placeholders.
    Expected:
      A: the chamber save sends T1 only           -> the sensors-table and range rows stay, unchanged
      B: it also sends T2 on the placeholder / 99 -> T2 is its own row; the other rows unchanged
         (before the fix: T2 took over BOTH sensors-table rows - one payload point matching two stored
          rows updates both, no error)
      C: T2 and T3 on the placeholder / 99, saved twice -> the second save succeeds, two rows
         (before the fix: error 8672 on the second save - each stored row matched by two points)
      D: then saved with T2 only                  -> T3 is soft-deleted (before: never removed)
      E: one payload names T2 twice on the placeholder / 99 -> refused with 51000, nothing written
      F: a chamber payload from an app before MBA-1039 sends back every row of the line: the unnamed
         sensors-table rows, the range row "200" and a NAMED sensors-table row (T7, real channel)
                                                  -> all skipped, no new chamber row (review round 3)
    The writers, through the real procedures (review of PR #146):
      G: ...V2 inserts a reading                  -> PointSource 2
      H: SaveCalibrationFilterValueV2 adds range 200 while a reading has NominalValue 200
                                                  -> a range row is created, PointSource 3
    The classification of rows written before the column (dbo.ClassifyMeasurementPointSource), on
    seeded rows with PointSource NULL:
      I: unnamed at (0,0) on 99 -> 2; unnamed at (0,0) on a real channel -> 2; named on 99 with a
         serial -> 2; named on 99 with no V2 value -> 1; "200" on channel 0 with nominal 200 -> 3;
         T3 at (0,0) on a REAL channel with a serial (AssignProductIdentificationData writes one onto
         chamber rows) -> 1; a placed T1 -> 1
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Placeholder INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE MabaID = N'NO_SENSOR' ORDER BY ID);
DECLARE @Sensor INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE ISNULL(MabaID, N'') <> N'NO_SENSOR' ORDER BY ID DESC);
IF @Placeholder IS NULL SET @Placeholder = @Sensor;   -- PROD: channel 99 alone marks a placeholder
DECLARE @Email NVARCHAR(255) = (SELECT TOP 1 Email FROM dbo.Users WHERE Email LIKE 'ezequiel_lo%' ORDER BY ID);
-- a device with no live points and no report being updated; ids differ between servers, so look one up
DECLARE @Item INT = (
    SELECT TOP 1 i.OrderDetailsItemId
    FROM dbo.OrderDetailsItems AS i
    WHERE i.IsDeleted = 0
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                      WHERE p.OrderDetailsItemId = i.OrderDetailsItemId AND p.IsDeleted = 0)
      AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv
                      WHERE rv.OrderDetailsItemId = i.OrderDetailsItemId AND rv.Status = N'Open')
    ORDER BY i.OrderDetailsItemId DESC);

IF @Sensor IS NULL OR @Email IS NULL OR @Item IS NULL
BEGIN
    SELECT N'SKIPPED' AS Result, N'a sensor, a user or a free device is missing' AS Reason;
    RETURN;
END

DECLARE @Results TABLE (Scenario NVARCHAR(80), Result NVARCHAR(400));
DECLARE @Id INT = 1, @Scenario NVARCHAR(80), @Error NVARCHAR(400), @ErrorNumber INT;
DECLARE @Head NVARCHAR(100) = N'{"OrderDetailsItemId":"' + CAST(@Item AS NVARCHAR(20)) + N'","Points":[';
DECLARE @T1 NVARCHAR(300) = N'{"MeasurmentPointName":"T1","MeasurmentPointCoordX":"40","MeasurmentPointCoordY":"10","SensorMeasurementDeviceId":"'
    + CAST(@Sensor AS NVARCHAR(20)) + N'","ChannelNumber":3}';
DECLARE @T2 NVARCHAR(300) = N'{"MeasurmentPointName":"T2","MeasurmentPointCoordX":"240","MeasurmentPointCoordY":"10","SensorMeasurementDeviceId":"'
    + CAST(@Placeholder AS NVARCHAR(20)) + N'","ChannelNumber":99}';
DECLARE @T3 NVARCHAR(300) = N'{"MeasurmentPointName":"T3","MeasurmentPointCoordX":"40","MeasurmentPointCoordY":"60","SensorMeasurementDeviceId":"'
    + CAST(@Placeholder AS NVARCHAR(20)) + N'","ChannelNumber":99}';
DECLARE @OldAppRow NVARCHAR(300) = N'{"MeasurmentPointName":"","MeasurmentPointCoordX":"0","MeasurmentPointCoordY":"0","SensorMeasurementDeviceId":"'
    + CAST(@Placeholder AS NVARCHAR(20)) + N'","ChannelNumber":99}';
DECLARE @OldAppRange NVARCHAR(300) = N'{"MeasurmentPointName":"200","MeasurmentPointCoordX":"0","MeasurmentPointCoordY":"0","SensorMeasurementDeviceId":"'
    + CAST(@Sensor AS NVARCHAR(20)) + N'","ChannelNumber":0}';
DECLARE @OldAppNamed NVARCHAR(300) = N'{"MeasurmentPointName":"T7","MeasurmentPointCoordX":"0","MeasurmentPointCoordY":"0","SensorMeasurementDeviceId":"'
    + CAST(@Sensor AS NVARCHAR(20)) + N'","ChannelNumber":5}';
DECLARE @First NVARCHAR(MAX), @Second NVARCHAR(MAX);

WHILE @Id <= 6
BEGIN
    SELECT @Scenario = CASE @Id
             WHEN 1 THEN N'A: chamber save sends T1 only'
             WHEN 2 THEN N'B: adds T2 on the placeholder / 99'
             WHEN 3 THEN N'C: T2 + T3 on the placeholder / 99, saved twice'
             WHEN 4 THEN N'D: T2 + T3, then T2 only'
             WHEN 5 THEN N'E: T2 twice in one payload'
             ELSE        N'F: payload carries a sensors-table row (app before MBA-1039)' END,
           @First = @Head + CASE @Id
             WHEN 1 THEN @T1
             WHEN 2 THEN @T1 + N',' + @T2
             WHEN 3 THEN @T1 + N',' + @T2 + N',' + @T3
             WHEN 4 THEN @T1 + N',' + @T2 + N',' + @T3
             WHEN 5 THEN @T1 + N',' + @T2 + N',' + @T2
             ELSE        @T1 + N',' + @OldAppRow + N',' + @OldAppRow + N',' + @OldAppRange + N',' + @OldAppNamed END + N']}',
           @Second = CASE @Id
             WHEN 3 THEN @Head + @T1 + N',' + @T2 + N',' + @T3 + N']}'
             WHEN 4 THEN @Head + @T1 + N',' + @T2 + N']}'
             ELSE NULL END,
           @Error = NULL, @ErrorNumber = NULL;
    BEGIN TRAN;

    INSERT dbo.MeasurmentPointsToOrderDetailsItems
        (OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName, MeasurmentPointCoordX,
         MeasurmentPointCoordY, ChannelNumber, UpdateUserID, MasterValue, MeasuredValue, NominalValue, PointSource)
    VALUES (@Item, @Placeholder, N'', 0, 0, 99, NULL, -20, -19.9, NULL, 2),
           (@Item, @Placeholder, N'', 0, 0, 99, NULL, 100, 100.2, NULL, 2),
           (@Item, @Sensor, N'200', 0, 0, 0, NULL, NULL, NULL, 200, 3),
           (@Item, @Sensor, N'T7', 0, 0, 5, NULL, 25, 25.1, NULL, 2),   -- a named sensors-table row
           (@Item, @Sensor, N'T1', 40, 10, 3, NULL, NULL, NULL, NULL, 1);

    BEGIN TRY
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItems @LoggedInUserEmail = @Email, @Data = @First;
        IF @Second IS NOT NULL
            EXEC dbo.AssignMeasurmentPointsToOrderDetailsItems @LoggedInUserEmail = @Email, @Data = @Second;
    END TRY
    BEGIN CATCH
        SELECT @ErrorNumber = ERROR_NUMBER(),
               @Error = N'error ' + CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N': ' + ERROR_MESSAGE();
        IF XACT_STATE() <> 0 ROLLBACK;   -- XACT_ABORT dooms it; nothing more can run inside it
    END CATCH

    INSERT @Results
    SELECT @Scenario,
           CASE
             WHEN @Id = 5 THEN CASE WHEN @ErrorNumber = 51000 THEN N'PASS' ELSE N'FAIL: expected 51000, got ' + ISNULL(@Error, N'no error') END
             WHEN @Error IS NOT NULL THEN N'FAIL: ' + @Error
             WHEN (SELECT COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
                   WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND PointSource = 2 AND MeasurmentPointName = N''
                     AND MeasurmentPointCoordX = 0 AND MeasurmentPointCoordY = 0
                     AND SensorMeasurementDeviceId = @Placeholder AND ChannelNumber = 99
                     AND MasterValue IN (-20, 100) AND MeasuredValue IN (-19.9, 100.2)) <> 2
               THEN N'FAIL: the sensors-table rows were deleted or changed'
             WHEN NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                              WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND PointSource = 3
                                AND MeasurmentPointName = N'200' AND ChannelNumber = 0)
               THEN N'FAIL: the temperature-range row was deleted or changed'
             WHEN NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                              WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND PointSource = 2
                                AND MeasurmentPointName = N'T7' AND ChannelNumber = 5 AND MasterValue = 25)
               THEN N'FAIL: the named sensors-table row was deleted or changed'
             WHEN @Id = 6 AND (SELECT COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
                               WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND ISNULL(PointSource, 1) = 1) <> 1
               THEN N'FAIL: the old-app payload added chamber rows'
             WHEN NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                              WHERE OrderDetailsItemId = @Item AND IsDeleted = 0
                                AND MeasurmentPointName = N'T1' AND SensorMeasurementDeviceId = @Sensor)
               THEN N'FAIL: T1 is gone'
             WHEN @Id IN (2, 3, 4) AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                                          WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND PointSource = 1
                                            AND MeasurmentPointName = N'T2' AND ChannelNumber = 99 AND MeasurmentPointCoordX = 240)
               THEN N'FAIL: T2 was not saved as its own chamber row'
             WHEN @Id = 3 AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                                          WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND PointSource = 1
                                            AND MeasurmentPointName = N'T3' AND ChannelNumber = 99)
               THEN N'FAIL: T3 is missing'
             WHEN @Id = 4 AND EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                                      WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND MeasurmentPointName = N'T3')
               THEN N'FAIL: T3 was not removed'
             WHEN (SELECT COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
                   WHERE OrderDetailsItemId = @Item AND IsDeleted = 0)
                  <> 5 + CASE @Id WHEN 2 THEN 1 WHEN 3 THEN 2 WHEN 4 THEN 1 ELSE 0 END
               THEN N'FAIL: unexpected number of live rows'
             ELSE N'PASS'
           END;

    IF XACT_STATE() <> 0 ROLLBACK;
    SET @Id += 1;
END

/* G, H: the writers stamp their source */
SELECT @Error = NULL;
BEGIN TRAN;
BEGIN TRY
    /* a reading with NominalValue 200, as the sensors table saves it */
    DECLARE @V2 NVARCHAR(MAX) = N'[{"OrderDetailsItemId":' + CAST(@Item AS NVARCHAR(20)) + N',"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"SensorMeasurementDeviceId":'
        + CAST(@Placeholder AS NVARCHAR(20)) + N',"ChannelNumber":99,"MasterValue":199.5,"NominalValue":200}]}]';
    EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @Email, @Data = @V2;
    EXEC dbo.SaveCalibrationFilterValueV2 @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item, @MasterValue = 200;
END TRY
BEGIN CATCH
    SET @Error = N'error ' + CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N': ' + ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK;
END CATCH
INSERT @Results
SELECT N'G: ...V2 inserts a reading',
       CASE WHEN @Error IS NOT NULL THEN N'FAIL: ' + @Error
            WHEN EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                         WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND ChannelNumber = 99 AND NominalValue = 200 AND PointSource = 2)
              THEN N'PASS' ELSE N'FAIL: the reading is missing or not PointSource 2' END
UNION ALL
SELECT N'H: range 200 added beside a reading with nominal 200',
       CASE WHEN @Error IS NOT NULL THEN N'FAIL: ' + @Error
            WHEN EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                         WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND ChannelNumber = 0 AND MeasurmentPointName = N'200' AND PointSource = 3)
              THEN N'PASS' ELSE N'FAIL: no range row with PointSource 3' END;
IF XACT_STATE() <> 0 ROLLBACK;

/* I: the classification of rows written before the column */
SELECT @Error = NULL;
DECLARE @Seeded TABLE (Label NVARCHAR(60), PointId INT, Expected TINYINT);
BEGIN TRAN;
BEGIN TRY
    INSERT dbo.MeasurmentPointsToOrderDetailsItems
        (OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName, MeasurmentPointCoordX,
         MeasurmentPointCoordY, ChannelNumber, NominalValue, SerialNumber, PointSource)
    OUTPUT CASE WHEN inserted.MeasurmentPointName = N'' AND inserted.ChannelNumber = 99 THEN N'unnamed at (0,0) on 99'
                WHEN inserted.MeasurmentPointName = N''  THEN N'unnamed at (0,0) on a real channel'
                WHEN inserted.MeasurmentPointName = N'T9' THEN N'named on 99 with a serial'
                WHEN inserted.MeasurmentPointName = N'T8' THEN N'named on 99, no V2 value'
                WHEN inserted.MeasurmentPointName = N'200' THEN N'range shape, nominal 200'
                WHEN inserted.MeasurmentPointName = N'T3' THEN N'T3 at (0,0) on a real channel, with a serial'
                ELSE N'placed T1' END,
           inserted.MeasurmentPointsToOrderDetailsItemId,
           CASE inserted.MeasurmentPointName WHEN N'' THEN 2 WHEN N'T9' THEN 2 WHEN N'200' THEN 3 ELSE 1 END
    INTO @Seeded (Label, PointId, Expected)
    VALUES (@Item, @Placeholder, N'',    0,  0,  99, NULL, NULL,      NULL),
           (@Item, @Sensor,      N'',    0,  0,  6,  NULL, NULL,      NULL),
           (@Item, @Placeholder, N'T9',  0,  0,  99, NULL, N'SN-1039', NULL),
           (@Item, @Placeholder, N'T8',  0,  0,  99, NULL, NULL,      NULL),
           (@Item, @Sensor,      N'200', 0,  0,  0,  200,  NULL,      NULL),
           (@Item, @Sensor,      N'T3',  0,  0,  4,  NULL, N'SN-1039', NULL),
           (@Item, @Sensor,      N'T1',  40, 10, 3,  NULL, NULL,      NULL);
    EXEC dbo.ClassifyMeasurementPointSource @Apply = 1, @OrderDetailsItemId = @Item, @Quiet = 1;
END TRY
BEGIN CATCH
    SET @Error = N'error ' + CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N': ' + ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK;
END CATCH
INSERT @Results
SELECT N'I: classify - ' + sd.Label,
       CASE WHEN @Error IS NOT NULL THEN N'FAIL: ' + @Error
            WHEN mp.PointSource = sd.Expected THEN N'PASS'
            ELSE N'FAIL: classified ' + ISNULL(CAST(mp.PointSource AS NVARCHAR(5)), N'NULL') + N', expected ' + CAST(sd.Expected AS NVARCHAR(5)) END
FROM @Seeded AS sd
LEFT JOIN dbo.MeasurmentPointsToOrderDetailsItems AS mp ON mp.MeasurmentPointsToOrderDetailsItemId = sd.PointId;
/* review round 3: a failed seed leaves @Seeded empty - report it rather than list nothing */
IF @Error IS NOT NULL AND NOT EXISTS (SELECT 1 FROM @Seeded)
    INSERT @Results VALUES (N'I: classify', N'FAIL: ' + @Error);
IF XACT_STATE() <> 0 ROLLBACK;

SELECT @Item AS Item, r.Scenario, r.Result FROM @Results AS r;
