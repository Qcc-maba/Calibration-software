/*
    Tests for "USB or network per computer, for a logger that has both"                 MBA-1126
        dbo.AssignMeasurmentDevicesToCalibrator (@WorkstationName -> dbo.LoggerLastStation.Connection),
        dbo.GetStationNetworkLoggers, dbo.GetLogersConfiguredByCalibrator @WorkstationName,
        dbo.GetLoggerStationConnections
    ---------------------------------------------------------------------------------------------
    Run against a database where all of the above are deployed. Anything other than 'PASS' in
    Result is a failure; 'SKIP' means the database holds no row that fits, and says which.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. The procedures run with XACT_ABORT ON, so a THROW dooms the transaction: each case
    reads what it needs into variables, rolls back, and only then records its result.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
        @A   an active user with a unique e-mail (the calibrator saving on both stations)
        @L   a live data logger with no relation, channel or last station ever
        @S   a live sensor
    The station names (MBA1126-TEST-*) and the address (10.99.99.98:3490) are made up; the rows they
    create are rolled back.

    Request under test (Nofar, Jira MBA-1071 comment 39310, point 2): each calibrator chooses the
    connection that suits them on their computer. Design: Jira MBA-1126.

    MBA-1129: no COM port is kept (dbo.LoggerStationComPort dropped). A station's USB choice now reads
    the logger row's IP as details (a network address, or nothing); the review-of-#168 exceptions
    (old case 4d, legacy COM port in IP, and case 6, a port saved on this station) are gone with it.
    Case 8: a station COM save with no port is accepted (51005 is gone).
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(80), Actual NVARCHAR(80),
                    Result NVARCHAR(80));

DROP TABLE IF EXISTS #Net;
CREATE TABLE #Net (MabaID NVARCHAR(100), IP NVARCHAR(100));
DROP TABLE IF EXISTS #Configured;
CREATE TABLE #Configured (LoggerMeasurementDeviceId INT, FlowRate NVARCHAR(20), Interval INT,
                          CommunicationProtocol NVARCHAR(100), CommunicationDetails NVARCHAR(100),
                          MabaID NVARCHAR(100), Model NVARCHAR(200), Manufacturer NVARCHAR(200),
                          ConnectionPoints INT, CountAssignedLoggers INT);
DROP TABLE IF EXISTS #Conn;
CREATE TABLE #Conn (LoggerMeasurementDeviceId INT, [Connection] NVARCHAR(10));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @A NVARCHAR(50), @L INT, @S INT, @Maba NVARCHAR(100);
DECLARE @StA NVARCHAR(128) = N'MBA1126-TEST-A', @StB NVARCHAR(128) = N'MBA1126-TEST-B';
DECLARE @Addr NVARCHAR(100) = N'10.99.99.98:3490';

SELECT TOP (1) @A = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

SELECT TOP (1) @L = md.ID, @Maba = md.MabaID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Data logger' AND md.IsDeleted = 0 AND md.MabaID IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.SensorToLoggerRelation AS r WHERE r.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.ChannelsToSensorRelation AS c WHERE c.LoggerMeasurementDeviceId = md.ID)
  AND NOT EXISTS (SELECT 1 FROM dbo.LoggerLastStation AS s WHERE s.LoggerMeasurementDeviceId = md.ID)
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
DECLARE @ConnBefore NVARCHAR(100) = (SELECT [Connection] FROM dbo.MeasurementDevices WHERE ID = @L);

/* ---------------------------------------------------------------------------------------------
   Case 1: a network logger (row: IP + address, saved from a page off any station) is put on USB on
   station A. A opens it on its COM port and does not dial it; the logger row keeps IP and its address,
   so station B still sees a network logger - but does not dial it, since it was not set up on B.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err1 NVARCHAR(4000), @RowConn1 NVARCHAR(100), @RowIp1 NVARCHAR(100), @Ls1 NVARCHAR(200),
        @DialA1 INT, @DialB1 INT, @CfgA1 NVARCHAR(200), @CfgB1 NVARCHAR(200), @StConnA1 NVARCHAR(10), @StConnB1 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;

    SELECT @RowConn1 = [Connection], @RowIp1 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    SELECT @Ls1 = CONCAT(WorkstationName, N' / ', [Connection]) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @DialA1 = COUNT(*) FROM #Net WHERE MabaID = @Maba; DELETE #Net;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @DialB1 = COUNT(*) FROM #Net WHERE MabaID = @Maba; DELETE #Net;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA1 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StB;
    SELECT @CfgB1 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StA;
    SELECT @StConnA1 = [Connection] FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StB;
    SELECT @StConnB1 = COUNT(*) FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err1 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'1a USB on A keeps the logger row (IP + address)', N'IP ' + @Addr, COALESCE(LEFT(@Err1, 80), CONCAT(@RowConn1, N' ', @RowIp1)),
  IIF(@Err1 IS NULL AND @RowConn1 = N'IP' AND @RowIp1 = @Addr, N'PASS', N'FAIL')),
 (N'1b ...records A / COM', @StA + N' / COM', COALESCE(LEFT(@Err1, 80), @Ls1),
  IIF(@Err1 IS NULL AND @Ls1 = @StA + N' / COM', N'PASS', N'FAIL')),
 (N'1c ...and no station dials it', N'A 0 / B 0', CONCAT(N'A ', @DialA1, N' / B ', @DialB1),
  IIF(@Err1 IS NULL AND @DialA1 = 0 AND @DialB1 = 0, N'PASS', N'FAIL')),
 (N'1d A reads COM; no port is kept, details = the row''s IP', N'COM ' + @Addr, COALESCE(LEFT(@Err1, 80), @CfgA1),
  IIF(@Err1 IS NULL AND @CfgA1 = N'COM ' + @Addr, N'PASS', N'FAIL')),
 (N'1e B reads the logger row (IP + address)', N'IP ' + @Addr, COALESCE(LEFT(@Err1, 80), @CfgB1),
  IIF(@Err1 IS NULL AND @CfgB1 = N'IP ' + @Addr, N'PASS', N'FAIL')),
 (N'1f GetLoggerStationConnections: A COM, B none', N'COM / 0', CONCAT(@StConnA1, N' / ', @StConnB1),
  IIF(@Err1 IS NULL AND @StConnA1 = N'COM' AND @StConnB1 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 2: then station B chooses the network. B dials it and A falls back to the logger row (no longer
   USB); then A takes it back on USB.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err2 NVARCHAR(4000), @Ls2 NVARCHAR(200), @DialB2 INT, @CfgA2 NVARCHAR(200), @RowIp2 NVARCHAR(100),
        @StConnB2 NVARCHAR(10), @StConnA2 INT, @Ls2b NVARCHAR(200), @DialB2b INT, @CfgA2b NVARCHAR(200);
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StB;

    SELECT @Ls2 = CONCAT(WorkstationName, N' / ', [Connection]) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    SELECT @RowIp2 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @DialB2 = COUNT(*) FROM #Net WHERE MabaID = @Maba AND IP = @Addr; DELETE #Net;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA2 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StB;
    SELECT @StConnB2 = [Connection] FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StA;
    SELECT @StConnA2 = COUNT(*) FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;

    /* A takes it back on USB; an older app still sends a port, which is ignored */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @Ls2b = CONCAT(WorkstationName, N' / ', [Connection]) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StB;
    SELECT @DialB2b = COUNT(*) FROM #Net WHERE MabaID = @Maba; DELETE #Net;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA2b = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err2 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'2a LAN on B moves it: B / IP', @StB + N' / IP', COALESCE(LEFT(@Err2, 80), @Ls2),
  IIF(@Err2 IS NULL AND @Ls2 = @StB + N' / IP', N'PASS', N'FAIL')),
 (N'2b ...B dials its address, which no COM save overwrote', N'1 / ' + @Addr, CONCAT(@DialB2, N' / ', @RowIp2),
  IIF(@Err2 IS NULL AND @DialB2 = 1 AND @RowIp2 = @Addr, N'PASS', N'FAIL')),
 (N'2c ...A falls back to the logger row, not USB', N'IP ' + @Addr, COALESCE(LEFT(@Err2, 80), @CfgA2),
  IIF(@Err2 IS NULL AND @CfgA2 = N'IP ' + @Addr, N'PASS', N'FAIL')),
 (N'2d GetLoggerStationConnections: B IP, A none', N'IP / 0', CONCAT(@StConnB2, N' / ', @StConnA2),
  IIF(@Err2 IS NULL AND @StConnB2 = N'IP' AND @StConnA2 = 0, N'PASS', N'FAIL')),
 (N'2e USB on A again: A / COM, B lets it go', @StA + N' / COM, B 0', COALESCE(LEFT(@Err2, 80), CONCAT(@Ls2b, N', B ', @DialB2b)),
  IIF(@Err2 IS NULL AND @Ls2b = @StA + N' / COM' AND @DialB2b = 0, N'PASS', N'FAIL')),
 (N'2f ...and A reads COM (details = the row''s IP)', N'COM ' + @Addr, COALESCE(LEFT(@Err2, 80), @CfgA2b),
  IIF(@Err2 IS NULL AND @CfgA2b = N'COM ' + @Addr, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 3: the other way round - a logger whose row says COM is put on the network on station A.
   The row keeps COM (the default elsewhere), A dials the address, and A reads IP.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err3 NVARCHAR(4000), @RowConn3 NVARCHAR(100), @DialA3 INT, @CfgA3 NVARCHAR(200), @CfgB3 NVARCHAR(200);
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    UPDATE dbo.MeasurementDevices SET [Connection] = N'COM' WHERE ID = @L;   /* a USB-by-default logger with an address */
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;

    SELECT @RowConn3 = [Connection] FROM dbo.MeasurementDevices WHERE ID = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @DialA3 = COUNT(*) FROM #Net WHERE MabaID = @Maba AND IP = @Addr; DELETE #Net;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA3 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StB;
    SELECT @CfgB3 = CommunicationProtocol FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err3 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'3a LAN on A keeps the logger row on COM', N'COM', COALESCE(LEFT(@Err3, 80), @RowConn3),
  IIF(@Err3 IS NULL AND @RowConn3 = N'COM', N'PASS', N'FAIL')),
 (N'3b ...A dials it', N'1', CONCAT(@DialA3, N''), IIF(@Err3 IS NULL AND @DialA3 = 1, N'PASS', N'FAIL')),
 (N'3c ...A reads IP + address, B reads COM', N'IP ' + @Addr + N' / COM', COALESCE(LEFT(@Err3, 80), CONCAT(@CfgA3, N' / ', @CfgB3)),
  IIF(@Err3 IS NULL AND @CfgA3 = N'IP ' + @Addr AND @CfgB3 = N'COM', N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 4: what a save without a station, or with another protocol, does. A COM save off any station no
   longer writes its port into IP (MBA-1126, replacing MBA-1122 decision 2 for COM): the address stays and A,
   on IP, still dials it. A station save with a protocol that is neither COM nor IP clears the row.
   (MBA-1129: the old 4d, a legacy COM port in IP, is gone; Clean-LoggerConnectionData.sql cleared them.)
   --------------------------------------------------------------------------------------------- */
DECLARE @Err4 NVARCHAR(4000), @Ls4 NVARCHAR(200), @DialA4 INT, @Rows4 INT, @CfgA4 NVARCHAR(200), @StConnA4 NVARCHAR(10),
        @RowIp4 NVARCHAR(100);
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM5',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    SELECT @RowIp4 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    SELECT @Ls4 = CONCAT(WorkstationName, N' / ', [Connection]) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @DialA4 = COUNT(*) FROM #Net WHERE MabaID = @Maba AND IP = @Addr; DELETE #Net;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA4 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StA;
    SELECT @StConnA4 = [Connection] FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;

    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'USB', @CommunicationDetails = N'',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @Rows4 = COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err4 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'4a COM save off any station keeps the address in IP', @Addr, COALESCE(LEFT(@Err4, 80), @RowIp4),
  IIF(@Err4 IS NULL AND @RowIp4 = @Addr, N'PASS', N'FAIL')),
 (N'4b ...and leaves A / IP', @StA + N' / IP', COALESCE(LEFT(@Err4, 80), @Ls4),
  IIF(@Err4 IS NULL AND @Ls4 = @StA + N' / IP', N'PASS', N'FAIL')),
 (N'4c ...A still dials the address, reads IP, app gets IP', N'1 / IP ' + @Addr + N' / IP',
  COALESCE(LEFT(@Err4, 80), CONCAT(@DialA4, N' / ', @CfgA4, N' / ', @StConnA4)),
  IIF(@Err4 IS NULL AND @DialA4 = 1 AND @CfgA4 = N'IP ' + @Addr AND @StConnA4 = N'IP', N'PASS', N'FAIL')),
 (N'4e station save with another protocol clears the row', N'0', COALESCE(LEFT(@Err4, 80), CONCAT(@Rows4, N'')),
  IIF(@Err4 IS NULL AND @Rows4 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 6: USB on A, then USB on B. The logger row's default is IP. B's USB save moves the one row to B,
   so A falls back to the logger row (MBA-1129: no saved port keeps A on COM any more), and A dials
   nothing, since the logger was last set up on B.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err6 NVARCHAR(4000), @CfgA6 NVARCHAR(200), @CfgB6 NVARCHAR(200), @StConnA6 NVARCHAR(10), @DialA6 INT;
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM5',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StB;

    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StA;
    SELECT @CfgA6 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails)
    FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Configured EXEC dbo.GetLogersConfiguredByCalibrator @LoggedInUserEmail = @A, @WorkstationName = @StB;
    SELECT @CfgB6 = CONCAT(CommunicationProtocol, N' ', CommunicationDetails) FROM #Configured WHERE LoggerMeasurementDeviceId = @L;
    DELETE #Configured;
    INSERT #Conn EXEC dbo.GetLoggerStationConnections @WorkstationName = @StA;
    SELECT @StConnA6 = [Connection] FROM #Conn WHERE LoggerMeasurementDeviceId = @L; DELETE #Conn;
    INSERT #Net EXEC dbo.GetStationNetworkLoggers @WorkstationName = @StA;
    SELECT @DialA6 = COUNT(*) FROM #Net WHERE MabaID = @Maba; DELETE #Net;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err6 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'6a USB on A then on B: A reads the logger row', N'IP ' + @Addr, COALESCE(LEFT(@Err6, 80), @CfgA6),
  IIF(@Err6 IS NULL AND @CfgA6 = N'IP ' + @Addr, N'PASS', N'FAIL')),
 (N'6b ...B reads COM (details = the row''s IP)', N'COM ' + @Addr, COALESCE(LEFT(@Err6, 80), @CfgB6),
  IIF(@Err6 IS NULL AND @CfgB6 = N'COM ' + @Addr, N'PASS', N'FAIL')),
 (N'6c ...the app has no choice for A, and A dials nothing', N' / 0', CONCAT(@StConnA6, N' / ', @DialA6),
  IIF(@Err6 IS NULL AND @StConnA6 IS NULL AND @DialA6 = 0, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 7 (review of #168): a logger row whose Connection is imported text ('RS-232') takes the station's
   choice, so ComServer does not read 232 baud from it; a COM or IP default is kept (case 1a, 3a).
   --------------------------------------------------------------------------------------------- */
DECLARE @Err7 NVARCHAR(4000), @RowConn7 NVARCHAR(100);
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    UPDATE dbo.MeasurementDevices SET [Connection] = N'RS-232' WHERE ID = @L;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'COM3',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @RowConn7 = [Connection] FROM dbo.MeasurementDevices WHERE ID = @L;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err7 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'7 RS-232 default + USB on A: the row becomes COM', N'COM', COALESCE(LEFT(@Err7, 80), @RowConn7),
  IIF(@Err7 IS NULL AND @RowConn7 = N'COM', N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 8 (MBA-1129): a station COM save with no port, or with something that is not a port, is
   accepted (51005 is gone) and records the station's choice; the logger row's IP is untouched.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err8 NVARCHAR(4000), @Ls8 NVARCHAR(200), @RowIp8 NVARCHAR(100), @Err8b NVARCHAR(4000);
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'IP', @CommunicationDetails = @Addr,
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0';
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    SELECT @Ls8 = CONCAT(WorkstationName, N' / ', [Connection]) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L;
    SELECT @RowIp8 = IP FROM dbo.MeasurementDevices WHERE ID = @L;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err8 = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @A, @LoggerMeasurementDeviceId = @L,
         @FlowRate = N'Slow', @Interval = 1, @CommunicationProtocol = N'COM', @CommunicationDetails = N'not a port',
         @SensorMeasurementDeviceId = @S, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'0',
         @WorkstationName = @StA;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err8b = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH
INSERT @Out (Test, Expected, Actual, Result) VALUES
 (N'8a station COM save with no port: saved, A / COM, IP kept', @StA + N' / COM, ' + @Addr,
  COALESCE(LEFT(@Err8, 80), CONCAT(@Ls8, N', ', @RowIp8)),
  IIF(@Err8 IS NULL AND @Ls8 = @StA + N' / COM' AND @RowIp8 = @Addr, N'PASS', N'FAIL')),
 (N'8b ...and with text that is not a port', N'no error', COALESCE(LEFT(@Err8b, 80), N'no error'),
  IIF(@Err8b IS NULL, N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   Case 5: the file left nothing behind.
   --------------------------------------------------------------------------------------------- */
DECLARE @Left INT = (SELECT COUNT(*) FROM dbo.SensorToLoggerRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.ChannelsToSensorRelation WHERE LoggerMeasurementDeviceId = @L)
                  + (SELECT COUNT(*) FROM dbo.LoggerLastStation WHERE LoggerMeasurementDeviceId = @L)
                  + IIF(EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE ID = @L
                                AND (ISNULL(IP, N'') <> ISNULL(@IpBefore, N'')
                                     OR ISNULL([Connection], N'') <> ISNULL(@ConnBefore, N''))), 1, 0);
INSERT @Out (Test, Expected, Actual, Result)
VALUES (N'5 nothing left behind on the test logger', N'0', CONCAT(@Left, N''), IIF(@Left = 0, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
