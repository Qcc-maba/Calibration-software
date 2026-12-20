/*
    Test - the chamber save (dbo.AssignMeasurmentPointsToOrderDetailsItems) touches only the chamber
    diagram's rows, and keys placeholder points by name (MBA-1039)
    Run with Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest (or the STAGE runner).
    Needs database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql.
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

IF @Sensor IS NULL OR @Email IS NULL OR @Item IS NULL OR COL_LENGTH('dbo.MeasurmentPointsToOrderDetailsItems', 'PointSource') IS NULL
BEGIN
    SELECT N'SKIPPED' AS Result, N'a sensor, a user, a free device or the PointSource column is missing' AS Reason;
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
DECLARE @First NVARCHAR(MAX), @Second NVARCHAR(MAX);

WHILE @Id <= 5
BEGIN
    SELECT @Scenario = CASE @Id
             WHEN 1 THEN N'A: chamber save sends T1 only'
             WHEN 2 THEN N'B: adds T2 on the placeholder / 99'
             WHEN 3 THEN N'C: T2 + T3 on the placeholder / 99, saved twice'
             WHEN 4 THEN N'D: T2 + T3, then T2 only'
             ELSE        N'E: T2 twice in one payload' END,
           @First = @Head + CASE @Id
             WHEN 1 THEN @T1
             WHEN 2 THEN @T1 + N',' + @T2
             WHEN 3 THEN @T1 + N',' + @T2 + N',' + @T3
             WHEN 4 THEN @T1 + N',' + @T2 + N',' + @T3
             ELSE        @T1 + N',' + @T2 + N',' + @T2 END + N']}',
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
                  <> 4 + CASE @Id WHEN 2 THEN 1 WHEN 3 THEN 2 WHEN 4 THEN 1 ELSE 0 END
               THEN N'FAIL: unexpected number of live rows'
             ELSE N'PASS'
           END;

    IF XACT_STATE() <> 0 ROLLBACK;
    SET @Id += 1;
END

SELECT @Item AS Item, r.Scenario, r.Result FROM @Results AS r;
