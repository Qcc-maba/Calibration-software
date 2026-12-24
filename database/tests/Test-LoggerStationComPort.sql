/*
    Tests for a serial logger's COM port kept per station PC                            MBA-1122
        dbo.AssignMeasurmentDevicesToCalibrator (@WorkstationName),
        dbo.GetLogersConfiguredByCalibrator (@WorkstationName, PortSavedOnStation),
        dbo.GetLoggerStationComPorts, table dbo.LoggerStationComPort
    ---------------------------------------------------------------------------------------------
    Run against a database where all of the above are deployed. Anything other than 'PASS' in
    Result is a failure; 'SKIP' means the database holds no row that fits, and says which.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. The procedures run with XACT_ABORT ON, so a THROW dooms the transaction: each case
    reads what it needs into variables, rolls back, and only then records its result.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
        @A   an active user with a unique e-mail
        @L   a live data logger with no relation, channel or station port ever, so it starts clean
        @S   a live sensor
    The station names are made up (MBA1122-TEST-*); the rows they create are rolled back.

    Decisions under test (Jira MBA-1122 comment 39231):
        1. a station that never saved a port for a logger gets the logger row's value;
        2. a save with no station name is exactly what it was before - except that, since MBA-1126, a COM
           save never writes the logger row's IP (it holds the network address).
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(60), Actual NVARCHAR(60),
                    Result NVARCHAR(80));

DROP TABLE IF EXISTS #Configured;
CREATE TABLE #Configured (LoggerMeasurementDeviceId INT, FlowRate NVARCHAR(20), Interval INT,
                          CommunicationProtocol NVARCHAR(100), CommunicationDetails NVARCHAR(100),
                          MabaID NVARCHAR(100), Model NVARCHAR(200), Manufacturer NVARCHAR(200),
                          ConnectionPoints INT, CountAssignedLoggers INT, PortSavedOnStation BIT);
DROP TABLE IF EXISTS #Ports;
CREATE TABLE #Ports (LoggerMeasurementDeviceId INT, COMAddress NVARCHAR(10));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @A NVARCHAR(50), @L INT, @S INT;
DECLARE @StA NVARCHAR(128) = N'MBA1122-TEST-A', @StB NVARCHAR(128) = N'MBA1122-TEST-B';

SELECT TOP (1) @A = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @L = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Data logger' AND md.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.SensorToLoggerRelation AS r WHERE r.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.ChannelsToSensorRelation AS c WHERE c.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.LoggerStationComPort AS p WHERE p.LoggerMeasurementDeviceId = md.ID)
ORDER BY md.ID;

SELECT TOP (1) @S = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Sensor' AND md.IsDeleted = 0
ORDER BY md.ID;

IF @A IS NULL OR @L IS NULL OR @S IS NULL
BEGIN
    INSERT @Out (Test, Expected, Actual, Result)
    VALUES (N'fixtures', N'1 user, 1 free logger, 1 sensor', N'missing',
            N'SKIP - ' + CONCAT(IIF(@A IS NULL, N'user ', N''), IIF(@L IS NULL, N'logger ', N''),
                                IIF(@S IS NULL, N'sensor', N'')));
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END

DECLARE @IpBefore NVARCHAR(100) = (SELECT IP FROM dbo.MeasurementDevices WHERE ID = @L);

/* ---------------------------------------------------------------------------------------------
   Case 1: no station name. MBA-1126 (replaces decision 2 for COM): a COM save never writes the logger
   row's IP, which holds the logger's network address; a legacy port already there stays and is read.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err1 NVARCHAR(4000), @Ip1 NVARCHAR(100), @Rows1 INT, @Details1 NVARCHAR(100), @OnSt1 BIT;
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.MeasurementDevices SET IP = N'COM2' WHERE ID = @L;   /* a legacy port on the logger row */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM9',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    SELECT @Ip1 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    SELECT @Rows1 = COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @Details1 = CommunicationDetails, @OnSt1 = PortSavedOnStation FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err1 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'1a no station: COM save leaves the logger row IP', N'COM2', COALESCE(LEFT(@Err1, 60), @Ip1),
  IIF(@Err1 IS NULL AND @Ip1 = N'COM2', N'PASS', N'FAIL')),
 (N'1b no station: no station row', N'0', CONCAT(@Rows1, N''), IIF(@Rows1 = 0, N'PASS', N'FAIL')),
 (N'1c station that never saved reads the logger row (decision 1)', N'COM2 / 0',
  CONCAT(@Details1, N' / ', CAST(@OnSt1 AS INT)), IIF(@Details1 = N'COM2' AND @OnSt1 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 2: two stations save their own ports; each reads its own, the logger row is left alone.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err2 NVARCHAR(4000), @Ip2 NVARCHAR(100), @Rows2 INT,
        @DetA NVARCHAR(100), @OnA BIT, @DetB NVARCHAR(100), @OnB BIT, @DetNone NVARCHAR(100), @OnNone BIT,
        @DetC NVARCHAR(100), @OnC BIT, @PortsA NVARCHAR(200), @Resave NVARCHAR(10), @RowsAfterResave INT,
        @CaseRows INT;
BEGIN TRY
    BEGIN TRAN;
    /* the legacy value: what the logger row held before stations kept their own (no save writes it since
       MBA-1126, so it is set directly) */
    UPDATE dbo.MeasurementDevices SET IP = N'COM2' WHERE ID = @L;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM7',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'com', @CommunicationDetails = N' com4 ',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StB;

    SELECT @Ip2 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    SELECT @Rows2 = COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L;

    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @DetA = CommunicationDetails, @OnA = PortSavedOnStation FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StB;
    SELECT @DetB = CommunicationDetails, @OnB = PortSavedOnStation FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A;
    SELECT @DetNone = CommunicationDetails, @OnNone = PortSavedOnStation FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = N'MBA1122-TEST-C';
    SELECT @DetC = CommunicationDetails, @OnC = PortSavedOnStation FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;

    INSERT #Ports EXEC dbo.GetLoggerStationComPorts @WorkstationName = @StA;
    SELECT @PortsA = STRING_AGG(COMAddress, N',') FROM #Ports WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Ports;

    /* the same station again, its name in another case: one row, updated */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM12',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = N'  mba1122-test-a ';
    SELECT @Resave = COMAddress FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L AND WorkstationName = @StA;
    SELECT @RowsAfterResave = COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L;

    /* rows and their number do not depend on the station */
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CaseRows = COUNT(*) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err2 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'2a station saves leave the logger row alone', N'COM2', COALESCE(LEFT(@Err2, 60), @Ip2),
  IIF(@Err2 IS NULL AND @Ip2 = N'COM2', N'PASS', N'FAIL')),
 (N'2b one row per station', N'2', CONCAT(@Rows2, N''), IIF(@Rows2 = 2, N'PASS', N'FAIL')),
 (N'2c station A reads its own port', N'COM7 / 1', CONCAT(@DetA, N' / ', CAST(@OnA AS INT)),
  IIF(@DetA = N'COM7' AND @OnA = 1, N'PASS', N'FAIL')),
 (N'2d station B reads its own port, normalised', N'COM4 / 1', CONCAT(@DetB, N' / ', CAST(@OnB AS INT)),
  IIF(@DetB = N'COM4' AND @OnB = 1, N'PASS', N'FAIL')),
 (N'2e no station name reads the logger row', N'COM2 / 0', CONCAT(@DetNone, N' / ', CAST(@OnNone AS INT)),
  IIF(@DetNone = N'COM2' AND @OnNone = 0, N'PASS', N'FAIL')),
 (N'2f another station reads the logger row', N'COM2 / 0', CONCAT(@DetC, N' / ', CAST(@OnC AS INT)),
  IIF(@DetC = N'COM2' AND @OnC = 0, N'PASS', N'FAIL')),
 (N'2g GetLoggerStationComPorts for station A', N'COM7', COALESCE(@PortsA, N'(none)'),
  IIF(@PortsA = N'COM7', N'PASS', N'FAIL')),
 (N'2h re-save, name in another case: updated in place', N'COM12 / 2',
  CONCAT(@Resave, N' / ', @RowsAfterResave), IIF(@Resave = N'COM12' AND @RowsAfterResave = 2, N'PASS', N'FAIL')),
 (N'2i one row per logger whatever the station', N'1', CONCAT(@CaseRows, N''), IIF(@CaseRows = 1, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 3: a station save of something that is not a COM port is refused, not written anywhere.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err3 NVARCHAR(4000), @Num3 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM0',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err3 = ERROR_MESSAGE(), @Num3 = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'3 station save of COM0 refused', N'51005', COALESCE(CONVERT(NVARCHAR(12), @Num3), N'(no error)'),
        IIF(@Num3 = 51005, N'PASS', N'FAIL'));

/* Case 3b (review of #159): a NULL port on a station save is refused too. NOT (NULL LIKE ...) is unknown, so it
   used to pass the check: with a row already saved for the station the save succeeded and silently kept the old
   port. The station saves COM7 first, so that is the case it would have hidden. */
DECLARE @Err3b NVARCHAR(4000), @Num3b INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM7',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = NULL,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err3b = ERROR_MESSAGE(), @Num3b = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'3b station save of a NULL port refused', N'51005', COALESCE(CONVERT(NVARCHAR(12), @Num3b), N'(no error)'),
        IIF(@Num3b = 51005, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 4: a network logger saved on a station keeps its address on the logger row.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err4 NVARCHAR(4000), @Ip4 NVARCHAR(100), @Rows4 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = N'10.3.3.250:3490',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @Ip4 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    SELECT @Rows4 = COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err4 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'4 IP logger on a station: address on the logger row, no station row', N'10.3.3.250:3490 / 0',
        COALESCE(LEFT(@Err4, 60), CONCAT(@Ip4, N' / ', @Rows4)),
        IIF(@Err4 IS NULL AND @Ip4 = N'10.3.3.250:3490' AND @Rows4 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 5: the file left nothing behind.
   --------------------------------------------------------------------------------------------- */
DECLARE @Left INT = (SELECT COUNT(*) FROM dbo.SensorToLoggerRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.ChannelsToSensorRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L)
                  + IIF(EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE ID = @L
                                AND ISNULL(IP, N'') <> ISNULL(@IpBefore, N'')), 1, 0);
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'5 nothing left behind on the test logger', N'0', CONCAT(@Left, N''), IIF(@Left = 0, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
