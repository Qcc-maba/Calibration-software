/*
    Tests for "a network logger belongs to the station it was set up on"                MBA-1071
        dbo.AssignMeasurmentDevicesToCalibrator (@WorkstationName -> dbo.LoggerLastStation),
        dbo.GetStationNetworkLoggers, table dbo.LoggerLastStation
    ---------------------------------------------------------------------------------------------
    Run against a database where all of the above are deployed. Anything other than 'PASS' in
    Result is a failure; 'SKIP' means the database holds no row that fits, and says which.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. The procedures run with XACT_ABORT ON, so a THROW dooms the transaction: each case
    reads what it needs into variables, rolls back, and only then records its result.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
        @A, @B  two active users with unique e-mails (one calibrator account on two stations, and a colleague)
        @L      a live data logger with no relation, channel, station port or last station ever
        @S      a live sensor
    The station names (MBA1071-TEST-*) and the address (10.99.99.99:3490) are made up; the rows they
    create are rolled back.

    Decision under test (Nofar, Jira MBA-1071 comment 39310): one calibrator account is on several
    stations at once, so a network logger is dialled by the station it was last set up on, not by the
    calibrator who saved it.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(60), Actual NVARCHAR(60),
                    Result NVARCHAR(80));

DROP TABLE IF EXISTS #Net;
CREATE TABLE #Net (MabaID NVARCHAR(100), IP NVARCHAR(100));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @A NVARCHAR(50), @B NVARCHAR(50), @L INT, @S INT, @Maba NVARCHAR(100);
DECLARE @StA NVARCHAR(128) = N'MBA1071-TEST-A', @StB NVARCHAR(128) = N'MBA1071-TEST-B';
DECLARE @Addr NVARCHAR(100) = N'10.99.99.99:3490';

SELECT TOP (1) @A = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @B = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50 AND u.Email <> @A
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @L = md.ID, @Maba = md.MabaID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Data logger' AND md.IsDeleted = 0 AND md.MabaID IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.SensorToLoggerRelation AS r WHERE r.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.ChannelsToSensorRelation AS c WHERE c.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.LoggerStationComPort AS p WHERE p.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.LoggerLastStation AS s WHERE s.LoggerMeasurementDeviceId = md.ID)
ORDER BY md.ID;

SELECT TOP (1) @S = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Sensor' AND md.IsDeleted = 0
ORDER BY md.ID;

IF @A IS NULL OR @B IS NULL OR @L IS NULL OR @S IS NULL
BEGIN
    INSERT @Out (Test, Expected, Actual, Result)
    VALUES (N'fixtures', N'2 users, 1 free logger, 1 sensor', N'missing',
            N'SKIP - ' + CONCAT(IIF(@A IS NULL OR @B IS NULL, N'users ', N''), IIF(@L IS NULL, N'logger ', N''),
                                IIF(@S IS NULL, N'sensor', N'')));
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END

DECLARE @IpBefore NVARCHAR(100) = (SELECT IP FROM dbo.MeasurementDevices WHERE ID = @L);
DECLARE @ConnBefore NVARCHAR(100) = (SELECT [Connection] FROM dbo.MeasurementDevices WHERE ID = @L);

/* ---------------------------------------------------------------------------------------------
   Case 1: a save on station A records A; A gets the logger, B does not.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err1 NVARCHAR(4000), @St1 NVARCHAR(128), @Rows1 INT, @OnA1 NVARCHAR(100), @IpA1 NVARCHAR(100), @OnB1 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @St1 = WorkstationName FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    SELECT @Rows1 = COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @OnA1 = MabaID, @IpA1 = IP FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @OnB1 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err1 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'1a save on station A records A, one row', @StA + N' / 1', COALESCE(LEFT(@Err1, 60), CONCAT(@St1, N' / ', @Rows1)),
  IIF(@Err1 IS NULL AND @St1 = @StA AND @Rows1 = 1, N'PASS', N'FAIL')),
 (N'1b station A gets the logger with its address', @Addr, COALESCE(LEFT(@Err1, 60), @IpA1),
  IIF(@Err1 IS NULL AND @OnA1 = @Maba AND @IpA1 = @Addr, N'PASS', N'FAIL')),
 (N'1c station B does not get it', N'0', CONCAT(@OnB1, N''), IIF(@Err1 IS NULL AND @OnB1 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 2: the SAME calibrator saves it on station B: it moves to B (one row), A no longer gets it.
   Then a colleague saves it on B: still B - the calibrator does not matter, only the station.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err2 NVARCHAR(4000), @St2 NVARCHAR(128), @Rows2 INT, @OnA2 INT, @OnB2 INT, @St2b NVARCHAR(128), @OnB2b INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = N'  mba1071-test-b ';   /* trimmed, and PC names are case-insensitive */
    SELECT @St2 = WorkstationName FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    SELECT @Rows2 = COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @OnA2 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @OnB2 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;

    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @B, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StB;
    SELECT @St2b = WorkstationName FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @OnB2b = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err2 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'2a same calibrator saves on B: moves to B, one row', N'B / 1', COALESCE(LEFT(@Err2, 60), CONCAT(@St2, N' / ', @Rows2)),
  IIF(@Err2 IS NULL AND @St2 = @StB AND @Rows2 = 1, N'PASS', N'FAIL')),
 (N'2b ...and only B gets it', N'A 0 / B 1', CONCAT(N'A ', @OnA2, N' / B ', @OnB2),
  IIF(@Err2 IS NULL AND @OnA2 = 0 AND @OnB2 = 1, N'PASS', N'FAIL')),
 (N'2c a colleague saving on B leaves it on B', N'B / 1', CONCAT(@St2b, N' / ', @OnB2b),
  IIF(@Err2 IS NULL AND @St2b = @StB AND @OnB2b = 1, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 3: a save with no station name (a page not on a station) leaves the station as it was.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err3 NVARCHAR(4000), @St3 NVARCHAR(128), @RowsNone INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    SELECT @RowsNone = COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @B, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = N'   ';
    SELECT @St3 = WorkstationName FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err3 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'3a no station name: no row', N'0', COALESCE(LEFT(@Err3, 60), CONCAT(@RowsNone, N'')),
  IIF(@Err3 IS NULL AND @RowsNone = 0, N'PASS', N'FAIL')),
 (N'3b blank station name leaves A', @StA, COALESCE(LEFT(@Err3, 60), @St3), IIF(@Err3 IS NULL AND @St3 = @StA, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 4: what the station does NOT get: a logger switched to COM on a station (MBA-1126: the save
   keeps the row as COM, where review of #166 cleared it), then made a network logger again from a page
   off any station; a logger with no address; a logger whose relations are all deleted; and a blank
   station name. Test-LoggerConnectionPerStation.sql covers the USB/network choice itself.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err4 NVARCHAR(4000), @St4 NVARCHAR(128), @Conn4 NVARCHAR(10), @Com4 INT, @OffStation4 INT, @NoAddr4 INT,
        @NoRel4 INT, @Blank4 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @St4 = WorkstationName, @Conn4 = [Connection] FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @Com4 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;

    /* the reviewer's case: back to a network logger, saved from a page that is not on a station */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @OffStation4 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;

    /* set up on A again, for the cases below */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    UPDATE dbo.MeasurementDevices SET IP = N'  ' WHERE ID = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @NoAddr4 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;

    UPDATE dbo.MeasurementDevices SET IP = @Addr WHERE ID = @L;
    UPDATE dbo.SensorToLoggerRelation SET IsDeleted = 1 WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @NoRel4 = COUNT(*) FROM #Net WHERE MabaID = @Maba;
    DELETE #Net;

    UPDATE dbo.SensorToLoggerRelation SET IsDeleted = 0 WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = N'  ';
    SELECT @Blank4 = COUNT(*) FROM #Net;
    DELETE #Net;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err4 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'4a a COM save on a station keeps its row as COM', @StA + N' / COM', COALESCE(LEFT(@Err4, 60), CONCAT(@St4, N' / ', @Conn4)),
  IIF(@Err4 IS NULL AND @St4 = @StA AND @Conn4 = N'COM', N'PASS', N'FAIL')),
 (N'4b ...and the COM logger is not dialled', N'0', CONCAT(@Com4, N''), IIF(@Err4 IS NULL AND @Com4 = 0, N'PASS', N'FAIL')),
 (N'4f IP again from off any station: old station does not dial it', N'0', CONCAT(@OffStation4, N''), IIF(@Err4 IS NULL AND @OffStation4 = 0, N'PASS', N'FAIL')),
 (N'4c no address: not dialled', N'0', CONCAT(@NoAddr4, N''), IIF(@Err4 IS NULL AND @NoAddr4 = 0, N'PASS', N'FAIL')),
 (N'4d no live relation: not dialled', N'0', CONCAT(@NoRel4, N''), IIF(@Err4 IS NULL AND @NoRel4 = 0, N'PASS', N'FAIL')),
 (N'4e blank station name gets nothing', N'0', CONCAT(@Blank4, N''), IIF(@Err4 IS NULL AND @Blank4 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 5: the file left nothing behind.
   --------------------------------------------------------------------------------------------- */
DECLARE @Left INT = (SELECT COUNT(*) FROM dbo.SensorToLoggerRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.ChannelsToSensorRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.LoggerStationComPort WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L)
                  + IIF(EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE ID = @L
                                AND (ISNULL(IP, N'') <> ISNULL(@IpBefore, N'')
                                     OR ISNULL([Connection], N'') <> ISNULL(@ConnBefore, N''))), 1, 0);
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'5 nothing left behind on the test logger', N'0', CONCAT(@Left, N''), IIF(@Left = 0, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
