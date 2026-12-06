/*
    Tests for the resolution a calibrator chooses for a master sensor in the logger dialog    MBA-843
        dbo.AssignMeasurmentDevicesToCalibrator (@DecimalPlaces), dbo.GetSensorsConfiguredByCalibrator,
        column dbo.SensorToLoggerRelation.DecimalPlaces
    ---------------------------------------------------------------------------------------------
    Anything other than PASS is a failure; SKIP means the database holds no row that fits.
    Each case runs in its own transaction and is rolled back. The procedure runs with XACT_ABORT ON,
    so a THROW dooms the transaction: a case reads what it needs, rolls back, then records it.
    Fixtures are picked from the data, never hard-coded (identities differ between STAGE and PROD).

        @U   an active user with a unique e-mail
        @L   a live data logger with no relation ever
        @S   a live sensor, given HighestDecimalPlaces = 3 inside each case

      1  a save with @DecimalPlaces = 2 stores 2 on the relation, and the reader returns it
      2  a later save without @DecimalPlaces keeps 2
      3  a save with 3 (= the sensor's highest) is accepted
      4  a save with 4 (> highest) is refused with 51004 and stores nothing
      5  with no highest known, 6 is accepted
      6  10 is refused with 51004 whatever the sensor says
      7  a saved 3 reads back as 2 once the sensor's highest drops to 2
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(40));

DROP TABLE IF EXISTS #Read;
CREATE TABLE #Read (LoggerMeasurementDeviceId INT, CommunicationDetails NVARCHAR(100), CommunicationProtocol NVARCHAR(100),
                    SensorMeasurementDeviceId INT, UnitId INT, WorkRangeUnitId INT, MabaID NVARCHAR(100), Model NVARCHAR(200),
                    SerialNumber NVARCHAR(200), Manufacturer NVARCHAR(200), DeviceRange NVARCHAR(400),
                    WorkRangeMin DECIMAL(18,6), WorkRangeMax DECIMAL(18,6), WorkRangeUnit NVARCHAR(50),
                    WorkRangeMin2 DECIMAL(18,6), WorkRangeMax2 DECIMAL(18,6), WorkRangeUnitId2 INT, WorkRangeUnit2 NVARCHAR(50),
                    WorkRangeMinOverall DECIMAL(18,6), WorkRangeMaxOverall DECIMAL(18,6), HasSecondRange BIT,
                    DecimalPlaces TINYINT, ChannelList NVARCHAR(MAX));

DECLARE @U NVARCHAR(50), @L INT, @S INT;

SELECT TOP (1) @U = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @L = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Data logger' AND md.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.SensorToLoggerRelation AS r WHERE r.LoggerMeasurementDeviceId = md.ID)
ORDER BY md.ID;

SELECT TOP (1) @S = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Sensor' AND md.IsDeleted = 0
ORDER BY md.ID;

IF @U IS NULL OR @L IS NULL OR @S IS NULL OR COL_LENGTH('dbo.SensorToLoggerRelation', 'DecimalPlaces') IS NULL
BEGIN
    SELECT Seq = 0, Test = N'fixtures', Expected = N'user, free logger, sensor, column', Actual = N'missing', Result = N'SKIP';
    RETURN;
END;

DECLARE @Stored TINYINT, @Read TINYINT, @Err INT, @Rows INT;

/* 1 + 2 */
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = 3, DefaultDecimalPlaces = 1 WHERE ID = @S;
EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
     @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
     @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1,2', @DecimalPlaces = 2;
SELECT @Stored = DecimalPlaces FROM dbo.SensorToLoggerRelation
WHERE SensorMeasurementDeviceId = @S AND LoggerMeasurementDeviceId = @L AND IsDeleted = 0;
INSERT #Read EXEC dbo.GetSensorsConfiguredByCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L;
SELECT @Read = DecimalPlaces FROM #Read WHERE SensorMeasurementDeviceId = @S;
INSERT @Out SELECT N'1 save 2 -> stored and read back', N'2 / 2', CONCAT(@Stored, N' / ', @Read),
       IIF(@Stored = 2 AND @Read = 2, N'PASS', N'FAIL');

EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
     @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
     @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1,2';
SELECT @Stored = DecimalPlaces FROM dbo.SensorToLoggerRelation
WHERE SensorMeasurementDeviceId = @S AND LoggerMeasurementDeviceId = @L AND IsDeleted = 0;
INSERT @Out SELECT N'2 save without it -> kept', N'2', CONCAT(@Stored, N''), IIF(@Stored = 2, N'PASS', N'FAIL');
ROLLBACK;

/* 3 */
SET @Stored = NULL;
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = 3 WHERE ID = @S;
EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
     @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
     @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1', @DecimalPlaces = 3;
SELECT @Stored = DecimalPlaces FROM dbo.SensorToLoggerRelation
WHERE SensorMeasurementDeviceId = @S AND LoggerMeasurementDeviceId = @L AND IsDeleted = 0;
ROLLBACK;
INSERT @Out SELECT N'3 save the highest (3) -> accepted', N'3', CONCAT(@Stored, N''), IIF(@Stored = 3, N'PASS', N'FAIL');

/* 4 */
SET @Err = NULL;
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = 3 WHERE ID = @S;
BEGIN TRY
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
         @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
         @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1', @DecimalPlaces = 4;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    -- read inside the (doomed) transaction, before the rollback hides whatever was written
    SELECT @Rows = COUNT(*) FROM dbo.SensorToLoggerRelation WHERE LoggerMeasurementDeviceId = @L;
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out SELECT N'4 save 4 (> highest 3) -> refused, nothing stored', N'51004, 0 rows', CONCAT(@Err, N', ', @Rows, N' rows'),
       IIF(@Err = 51004 AND @Rows = 0, N'PASS', N'FAIL');

/* 5 */
SET @Stored = NULL;
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = NULL WHERE ID = @S;
EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
     @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
     @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1', @DecimalPlaces = 6;
SELECT @Stored = DecimalPlaces FROM dbo.SensorToLoggerRelation
WHERE SensorMeasurementDeviceId = @S AND LoggerMeasurementDeviceId = @L AND IsDeleted = 0;
ROLLBACK;
INSERT @Out SELECT N'5 no highest known, 6 -> accepted', N'6', CONCAT(@Stored, N''), IIF(@Stored = 6, N'PASS', N'FAIL');

/* 6 */
SET @Err = NULL;
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = NULL WHERE ID = @S;
BEGIN TRY
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
         @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
         @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1', @DecimalPlaces = 10;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out SELECT N'6 save 10 -> refused', N'51004', CONCAT(@Err, N''), IIF(@Err = 51004, N'PASS', N'FAIL');

/* 7 */
SET @Read = NULL;
DELETE #Read;
BEGIN TRAN;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = 3, DefaultDecimalPlaces = 1 WHERE ID = @S;
EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L, @FlowRate = N'Slow',
     @Interval = 30, @CommunicationProtocol = N'USB', @CommunicationDetails = N'COM9', @SensorMeasurementDeviceId = @S,
     @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1', @DecimalPlaces = 3;
UPDATE dbo.MeasurementDevices SET HighestDecimalPlaces = 2 WHERE ID = @S;
INSERT #Read EXEC dbo.GetSensorsConfiguredByCalibrator @LoggedInUserEmail = @U, @LoggerMeasurementDeviceId = @L;
SELECT @Read = DecimalPlaces FROM #Read WHERE SensorMeasurementDeviceId = @S;
ROLLBACK;
INSERT @Out SELECT N'7 saved 3, highest lowered to 2 -> reads 2', N'2', CONCAT(@Read, N''), IIF(@Read = 2, N'PASS', N'FAIL');

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
