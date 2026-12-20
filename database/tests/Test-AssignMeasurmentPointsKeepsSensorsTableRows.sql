/*
    Test - the chamber save (dbo.AssignMeasurmentPointsToOrderDetailsItems) leaves the sensors
    table's rows alone (MBA-1039)
    Run with Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest (or the STAGE runner).
    Every scenario runs in its own transaction that is rolled back, so nothing is kept.

    Setup, per scenario: a device with two sensors-table rows as ...V2 writes them (no name, (0,0),
    NO_SENSOR, channel 99, different readings) and one chamber point T1 on a real sensor.
    Expected:
      A: the chamber save sends T1 only                -> both sensors-table rows still live, unchanged
      B: it also sends a chamber point T2 on NO_SENSOR / channel 99
                                                       -> saved as its own row; both sensors-table rows
                                                          still live, unchanged
    Before the fix, A soft-deleted both sensors-table rows, and B failed with error 8672 (the MERGE
    matched both of them to T2).
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @NoSensor INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE MabaID = N'NO_SENSOR' ORDER BY ID);
DECLARE @Sensor INT = (SELECT TOP 1 ID FROM dbo.MeasurementDevices WHERE ISNULL(MabaID, N'') <> N'NO_SENSOR' ORDER BY ID DESC);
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

IF @NoSensor IS NULL OR @Sensor IS NULL OR @Email IS NULL OR @Item IS NULL
BEGIN
    SELECT N'SKIPPED' AS Result, N'NO_SENSOR, a sensor, a user or a free device is missing' AS Reason;
    RETURN;
END

DECLARE @Results TABLE (Scenario NVARCHAR(80), Result NVARCHAR(400));
DECLARE @Id INT = 1, @Scenario NVARCHAR(80), @Data NVARCHAR(MAX), @Error NVARCHAR(400);
DECLARE @ChamberT1 NVARCHAR(400) =
    N'{"MeasurmentPointName":"T1","MeasurmentPointCoordX":"40","MeasurmentPointCoordY":"10","SensorMeasurementDeviceId":"'
    + CAST(@Sensor AS NVARCHAR(20)) + N'","ChannelNumber":3}';
DECLARE @ChamberT2 NVARCHAR(400) =
    N'{"MeasurmentPointName":"T2","MeasurmentPointCoordX":"240","MeasurmentPointCoordY":"10","SensorMeasurementDeviceId":"'
    + CAST(@NoSensor AS NVARCHAR(20)) + N'","ChannelNumber":99}';

WHILE @Id <= 2
BEGIN
    SET @Scenario = CASE @Id WHEN 1 THEN N'A: chamber save sends T1 only'
                             ELSE N'B: chamber save adds T2 on NO_SENSOR / channel 99' END;
    SET @Error = NULL;
    BEGIN TRAN;

    -- the two sensors-table rows, as ...V2 stores them, and the chamber point T1
    INSERT dbo.MeasurmentPointsToOrderDetailsItems
        (OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName, MeasurmentPointCoordX,
         MeasurmentPointCoordY, ChannelNumber, UpdateUserID, MasterValue, MeasuredValue)
    VALUES (@Item, @NoSensor, N'', 0, 0, 99, NULL, -20, -19.9),
           (@Item, @NoSensor, N'', 0, 0, 99, NULL, 100, 100.2),
           (@Item, @Sensor, N'T1', 40, 10, 3, NULL, NULL, NULL);

    SET @Data = N'{"OrderDetailsItemId":"' + CAST(@Item AS NVARCHAR(20)) + N'","Points":['
              + @ChamberT1 + CASE WHEN @Id = 2 THEN N',' + @ChamberT2 ELSE N'' END + N']}';
    BEGIN TRY
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItems @LoggedInUserEmail = @Email, @Data = @Data;
    END TRY
    BEGIN CATCH
        SET @Error = N'error ' + CAST(ERROR_NUMBER() AS NVARCHAR(10)) + N': ' + ERROR_MESSAGE();
        IF XACT_STATE() <> 0 ROLLBACK;   -- XACT_ABORT dooms it; nothing more can run inside it
    END CATCH

    INSERT @Results
    SELECT @Scenario,
           CASE
             WHEN @Error IS NOT NULL THEN N'FAIL: ' + @Error
             WHEN (SELECT COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
                   WHERE OrderDetailsItemId = @Item AND IsDeleted = 0 AND MeasurmentPointName = N''
                     AND MeasurmentPointCoordX = 0 AND MeasurmentPointCoordY = 0
                     AND SensorMeasurementDeviceId = @NoSensor AND ChannelNumber = 99
                     AND MasterValue IN (-20, 100) AND MeasuredValue IN (-19.9, 100.2)) <> 2
               THEN N'FAIL: the sensors-table rows were deleted or changed'
             WHEN NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                              WHERE OrderDetailsItemId = @Item AND IsDeleted = 0
                                AND MeasurmentPointName = N'T1' AND SensorMeasurementDeviceId = @Sensor)
               THEN N'FAIL: T1 is gone'
             WHEN @Id = 2 AND NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                                          WHERE OrderDetailsItemId = @Item AND IsDeleted = 0
                                            AND MeasurmentPointName = N'T2' AND SensorMeasurementDeviceId = @NoSensor
                                            AND ChannelNumber = 99 AND MeasurmentPointCoordX = 240)
               THEN N'FAIL: T2 was not saved as its own row'
             WHEN (SELECT COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
                   WHERE OrderDetailsItemId = @Item AND IsDeleted = 0) <> 3 + CASE WHEN @Id = 2 THEN 1 ELSE 0 END
               THEN N'FAIL: unexpected number of live rows'
             ELSE N'PASS'
           END;

    IF XACT_STATE() <> 0 ROLLBACK;
    SET @Id += 1;
END

SELECT @Item AS Item, r.Scenario, r.Result FROM @Results AS r;
