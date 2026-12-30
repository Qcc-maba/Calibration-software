/*
    MBA-1012 6a: dbo.SaveCalibrationSamples and dbo.LinkCalibrationReportSamples.
                                                                            Writes and rolls back.

    - A dry run inserts nothing and says what it would insert; the real run inserts it.
    - Sending the same scans again inserts nothing (they are already there); a scan sent twice in one
      chunk counts once.
    - A stored row sent again with another value is a conflict: counted, listed, and the stored row kept.
    - Malformed input is refused with 51000.
    - A device's report is linked to the loggers whose samples carry one of its sensors inside its
      cycles: one range per logger, answered with the scans and channel rows the server holds in it.
      The range is the cycle's window, stored in UTC since MBA-1020, so scans copied
      after the Send fall inside it, and a logger whose scans arrive after the Send is linked then. Another
      sensor's logger is not linked; with no cycle left the device's set is cleared.

    Run on STAGE:
        Invoke-CalibratorStageSqlFile.ps1 -Path database\tests\Test-CalibrationSamples.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;  /* a refusal must not end the script */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(400), Actual NVARCHAR(400));
DROP TABLE IF EXISTS #R;
CREATE TABLE #R (Received INT, Inserted INT, WouldInsert INT, AlreadyThere INT, Conflicts INT, Relinked INT, RelinkFailed INT, RelinksGivenUp INT, ConflictSamples NVARCHAR(MAX));
DROP TABLE IF EXISTS #G;
CREATE TABLE #G (LoggerKey NVARCHAR(64), FromUtc DATETIME2(3), ToUtc DATETIME2(3), Outcome VARCHAR(10),
                 ScansOnServer INT, RowsOnServer INT);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID);
DECLARE @Logger NVARCHAR(64) = N'TEST-' + LEFT(CONVERT(NVARCHAR(36), NEWID()), 8);
DECLARE @Other NVARCHAR(64) = N'TEST-' + LEFT(CONVERT(NVARCHAR(36), NEWID()), 8);
/* a live order line that already has cycles; the test's cycle goes far in the future */
DECLARE @Line INT = (SELECT TOP (1) cc.OrderDetailsItemId FROM dbo.CalibrationCycles AS cc
                     JOIN dbo.OrderDetailsItems AS oi ON oi.OrderDetailsItemId = cc.OrderDetailsItemId
                     WHERE cc.IsDeleted = 0 ORDER BY cc.OrderDetailsItemId DESC);
/* a live sensor with a MABA number, for the cycle's measurement point */
DECLARE @SensorDevice INT, @SensorMaba NVARCHAR(50);
SELECT TOP (1) @SensorDevice = ID, @SensorMaba = MabaID FROM dbo.MeasurementDevices
WHERE IsDeleted = 0 AND NULLIF(LTRIM(RTRIM(MabaID)), N'') IS NOT NULL ORDER BY ID;
/* MBA-1020: cycles are stored in UTC; the station's 09:59-10:00:45 (Israel, UTC+2 in January) */
DECLARE @T1 DATETIME2(0) = '2099-01-01T07:59:00', @T1End DATETIME2(0) = '2099-01-01T08:00:45';
DECLARE @Returned TABLE (CycleUid UNIQUEIDENTIFIER);
DECLARE @U UNIQUEIDENTIFIER = NEWID();
DECLARE @Error NVARCHAR(400);

IF @Email IS NULL OR @Line IS NULL OR @SensorDevice IS NULL
BEGIN
    SELECT Test = N'0 prerequisites', Expected = N'user, line and sensor found',
           Actual = CONCAT(N'user ', @Email, N', line ', @Line, N', sensor ', @SensorDevice), Result = N'FAIL';
    RETURN;
END

/* two scans, the second with channel 12 disconnected */
DECLARE @Two NVARCHAR(MAX) = REPLACE(N'[
 {"session":"T-1","seq":10,"logger":"@L","serial":"FLUKE,2625A","time":"2099-01-01T10:00:00.500","utc":"2099-01-01T08:00:00.500Z",
  "channels":[{"ch":11,"sensor":"@S","raw":22.1,"value":22.23362,"units":"Celsius","flag":null},
              {"ch":12,"sensor":"@S","raw":22.2,"value":22.33,"units":"Celsius","flag":null}]},
 {"session":"T-1","seq":11,"logger":"@L","serial":"FLUKE,2625A","time":"2099-01-01T10:00:30.500","utc":"2099-01-01T08:00:30.500Z",
  "channels":[{"ch":11,"sensor":"@S","raw":22.1,"value":22.23362,"units":"Celsius","flag":null},
              {"ch":12,"sensor":"@S","raw":null,"value":null,"units":"Celsius","flag":"D"}]}]', N'@L', @Logger);
SET @Two = REPLACE(@Two, N'@S', @SensorMaba);

BEGIN TRANSACTION;

/* 1. dry run */
INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Two;
INSERT @Out SELECT N'1 dry run: would insert 4, inserts nothing', N'4 | 0 | 0 rows',
    CONCAT((SELECT WouldInsert FROM #R), N' | ', (SELECT Inserted FROM #R), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationSamples WHERE LoggerKey = @Logger), N' rows');

/* 2. apply */
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Two, @Apply = 1;
INSERT @Out SELECT N'2 apply: 4 received, 4 inserted', N'4 | 4 | 4 rows',
    CONCAT((SELECT Received FROM #R), N' | ', (SELECT Inserted FROM #R), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationSamples WHERE LoggerKey = @Logger), N' rows');
INSERT @Out SELECT N'2 stored as sent: local + UTC time, raw, value, flag, session',
    N'2099-01-01 10:00:30.500 | 2099-01-01 08:00:30.500 | NULL | NULL | D | T-1/11',
    (SELECT CONCAT(CONVERT(VARCHAR(23), ScanTimeLocal, 121), N' | ', CONVERT(VARCHAR(23), ScanTimeUtc, 121), N' | ',
                   ISNULL(CONVERT(NVARCHAR(30), RawValue), N'NULL'), N' | ', ISNULL(CONVERT(NVARCHAR(30), Value), N'NULL'), N' | ',
                   Flag, N' | ', SessionId, N'/', Seq)
     FROM dbo.CalibrationSamples WHERE LoggerKey = @Logger AND Channel = 12 AND ScanTimeUtc = '2099-01-01T08:00:30.500');

/* 3. the same scans again */
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Two, @Apply = 1;
INSERT @Out SELECT N'3 sent again: nothing inserted, all already there', N'0 | 4 | 0',
    CONCAT((SELECT Inserted FROM #R), N' | ', (SELECT AlreadyThere FROM #R), N' | ', (SELECT Conflicts FROM #R));

/* 4. a stored row sent with another value */
DECLARE @Changed NVARCHAR(MAX) = REPLACE(REPLACE(@Two, N'"raw":22.2,"value":22.33', N'"raw":22.9,"value":23.03'), N'"seq":11', N'"seq":111');
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Changed, @Apply = 1;
INSERT @Out SELECT N'4 a changed value: one conflict, three the same, nothing inserted', N'1 | 3 | 0',
    CONCAT((SELECT Conflicts FROM #R), N' | ', (SELECT AlreadyThere FROM #R), N' | ', (SELECT Inserted FROM #R));
INSERT @Out SELECT N'4 the conflict is listed with both values', N'12 | 22.9 | 22.2',
    (SELECT CONCAT(JSON_VALUE(ConflictSamples, '$[0].ch'), N' | ', CONVERT(NVARCHAR(30), CONVERT(FLOAT, JSON_VALUE(ConflictSamples, '$[0].sentRaw'))), N' | ',
                   CONVERT(NVARCHAR(30), CONVERT(FLOAT, JSON_VALUE(ConflictSamples, '$[0].storedRaw')))) FROM #R);
INSERT @Out SELECT N'4 the stored row is kept', N'22.2',
    (SELECT CONVERT(NVARCHAR(30), RawValue) FROM dbo.CalibrationSamples
     WHERE LoggerKey = @Logger AND Channel = 12 AND ScanTimeUtc = '2099-01-01T08:00:00.500');

/* 5. a scan sent twice in one chunk counts once */
DECLARE @Twice NVARCHAR(MAX) = REPLACE(REPLACE(N'[
 {"session":"T-1","seq":20,"logger":"@L","serial":null,"time":"2099-01-01T10:01:00","utc":"2099-01-01T08:01:00Z",
  "channels":[{"ch":11,"raw":22.0}]},
 {"session":"T-1","seq":21,"logger":"@L","serial":null,"time":"2099-01-01T10:01:00","utc":"2099-01-01T08:01:00Z",
  "channels":[{"ch":11,"raw":22.0}]}]', N'@L', @Logger), NCHAR(13), N'');
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Twice, @Apply = 1;
INSERT @Out SELECT N'5 twice in one chunk: received and inserted once', N'1 | 1 | seq 20',
    CONCAT((SELECT Received FROM #R), N' | ', (SELECT Inserted FROM #R), N' | seq ',
           (SELECT Seq FROM dbo.CalibrationSamples WHERE LoggerKey = @Logger AND ScanTimeUtc = '2099-01-01T08:01:00'));

/* 7. a device's report linked to its samples */
INSERT INTO @Returned
EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
     @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1End, @CalibrationCycleName = N'MBA-1012 samples test',
     @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL, @CycleUid = @U;
INSERT INTO dbo.MeasurmentPointsToCalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate, SensorMeasurementDeviceId,
    MeasurmentPointName, MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber, CreateDate)
VALUES (@Line, @T1, @SensorDevice, N'MBA-1012 samples test', 0, 0, 11, SYSUTCDATETIME());
/* another logger in the same minutes, carrying another sensor: not this device's */
DECLARE @OtherSensor NVARCHAR(MAX) = REPLACE(N'[{"session":"T-2","seq":5,"logger":"@O","time":"2099-01-01T10:00:10","utc":"2099-01-01T08:00:10Z",
  "channels":[{"ch":1,"sensor":"NOT-THIS-DEVICE","raw":21.0}]}]', N'@O', @Other);
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @OtherSensor, @Apply = 1;

INSERT INTO #G EXEC dbo.LinkCalibrationReportSamples @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
     @MbaReportNumber = N'9999999\1';
INSERT @Out SELECT N'7 dry run: one range answered, nothing saved', N'1 | WouldSave | 0 rows',
    CONCAT((SELECT COUNT(*) FROM #G), N' | ', (SELECT TOP (1) Outcome FROM #G), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE LoggerKey IN (@Logger, @Other)), N' rows');
DELETE #G;
INSERT INTO #G EXEC dbo.LinkCalibrationReportSamples @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line,
     @MbaReportNumber = N'9999999\1', @Apply = 1;
/* the range is the cycle's own window: cycles are stored in UTC since MBA-1020 */
DECLARE @FromUtc VARCHAR(23) = CONVERT(VARCHAR(23), CAST(@T1 AS DATETIME2(3)), 121);
DECLARE @ToUtc VARCHAR(23) = CONVERT(VARCHAR(23), CAST(@T1End AS DATETIME2(3)), 121);
INSERT @Out SELECT N'7 linked: the sensor''s logger, over the cycle''s window',
    CONCAT(@Logger, N' | ', @FromUtc, N' - ', @ToUtc, N' | saved 1'),
    (SELECT CONCAT(g.LoggerKey, N' | ', CONVERT(VARCHAR(23), g.FromUtc, 121), N' - ', CONVERT(VARCHAR(23), g.ToUtc, 121), N' | saved ',
                   (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Logger))
     FROM #G AS g);
INSERT @Out SELECT N'7 the window holds its 2 scans and 4 channel rows', N'2 scans | 4 rows',
    (SELECT CONCAT(g.ScansOnServer, N' scans | ', g.RowsOnServer, N' rows') FROM #G AS g);
INSERT @Out SELECT N'7 another sensor''s logger is not linked', N'0',
    CONVERT(NVARCHAR(10), (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE LoggerKey = @Other));
INSERT @Out SELECT N'7 the Send is recorded for later samples', N'1 | 9999999\1',
    (SELECT CONCAT(COUNT(*), N' | ', MAX(MbaReportNumber)) FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line);

/* 7c. a relink that failed is tried again by the next call, whatever its chunk holds (review of #131) */
UPDATE dbo.CalibrationReportSampleLinks SET NeedsRelink = 1 WHERE OrderDetailsItemId = @Line;
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Two, @Apply = 1;
INSERT @Out SELECT N'7c a device marked NeedsRelink: linked again by a chunk with nothing new', N'0 | 1 | 0 | 0',
    CONCAT((SELECT Inserted FROM #R), N' | ', (SELECT Relinked FROM #R), N' | ', (SELECT RelinkFailed FROM #R), N' | ',
           (SELECT CONVERT(INT, NeedsRelink) FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line));

/* 7c'. a relink that failed 8 times is not tried again (review of #131: bounded retries) */
UPDATE dbo.CalibrationReportSampleLinks SET NeedsRelink = 1, RelinkAttempts = 8 WHERE OrderDetailsItemId = @Line;
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Two, @Apply = 1;
INSERT @Out SELECT N'7c after 8 failed tries it is left alone, and reported', N'0 | 1 | yes',
    CONCAT((SELECT Relinked FROM #R), N' | ', (SELECT CONVERT(INT, NeedsRelink) FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line),
           N' | ', CASE WHEN (SELECT RelinksGivenUp FROM #R) >= 1 THEN N'yes' ELSE N'no' END);
UPDATE dbo.CalibrationReportSampleLinks SET NeedsRelink = 0, RelinkAttempts = 0 WHERE OrderDetailsItemId = @Line;

/* 7e. an empty freeze is [], not NULL (review of #131) */
INSERT @Out SELECT N'7e the Send froze its windows and sensors as JSON, and their span', N'yes | yes | yes',
    (SELECT CONCAT(CASE WHEN ISJSON(Windows) = 1 THEN N'yes' ELSE N'no' END, N' | ', CASE WHEN ISJSON(Sensors) = 1 THEN N'yes' ELSE N'no' END,
                   N' | ', CASE WHEN WindowsFromUtc <= CONVERT(DATETIME2(3), @FromUtc) AND WindowsToUtc >= CONVERT(DATETIME2(3), @ToUtc)
                                THEN N'yes' ELSE N'no' END)
     FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line);

/* 7g. a relink decided before a re-Send committed (review of #131, round 8): it finds nothing frozen, so it links
   as the Send would, for the re-sent report, instead of clearing NeedsRelink with nothing linked */
UPDATE dbo.CalibrationReportSampleLinks
SET MbaReportNumber = N'9999999\2', RequestedUtc = SYSUTCDATETIME(), NeedsRelink = 1, RelinkAttempts = 0,
    Windows = NULL, Sensors = NULL, WindowsFromUtc = NULL, WindowsToUtc = NULL
WHERE OrderDetailsItemId = @Line;
DROP TABLE IF EXISTS #Linked;
CREATE TABLE #Linked (LoggerKey NVARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, FromUtc DATETIME2(3) NOT NULL, ToUtc DATETIME2(3) NOT NULL);
DECLARE @StaleUser INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @Email ORDER BY ID);
EXEC dbo.RefreshCalibrationReportSampleRanges @OrderDetailsItemId = @Line, @MbaReportNumber = N'9999999\1',
     @UserId = @StaleUser, @Apply = 1, @Replace = 0;
INSERT @Out SELECT N'7g stale relink after a re-Send: refrozen, cleared, re-sent report', N'yes | 0 | 1 | 9999999\2',
    CONCAT((SELECT CASE WHEN ISJSON(Windows) = 1 THEN N'yes' ELSE N'no' END FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line),
           N' | ', (SELECT CONVERT(INT, NeedsRelink) FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line),
           N' | ', (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Logger),
           N' | ', (SELECT MAX(MbaReportNumber) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line));
DROP TABLE #Linked;

/* 7b. samples copied after the Send: the device is linked again (review of #131) */
DECLARE @Late NVARCHAR(64) = N'TEST-' + LEFT(CONVERT(NVARCHAR(36), NEWID()), 8);
DECLARE @LateScans NVARCHAR(MAX) = REPLACE(REPLACE(N'[{"session":"T-3","seq":7,"logger":"@K","time":"2099-01-01T10:00:20","utc":"2099-01-01T08:00:20Z",
  "channels":[{"ch":3,"sensor":"@S","raw":21.5}]}]', N'@K', @Late), N'@S', @SensorMaba);
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @LateScans, @Apply = 1;
INSERT @Out SELECT N'7b a late logger''s scan: stored, the device linked again, the logger in its ranges', N'1 | 1 | 1',
    CONCAT((SELECT Inserted FROM #R), N' | ', (SELECT Relinked FROM #R), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Late));
/* 7d. frozen at Send (decided by Ezequiel): the cycle deleted after the Send, a late scan in its window still adds
   its logger, and the ranges the Send made stay */
EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line, @CalibrationCycleStartDate = @T1;
DECLARE @Later NVARCHAR(64) = N'TEST-' + LEFT(CONVERT(NVARCHAR(36), NEWID()), 8);
DECLARE @LaterScans NVARCHAR(MAX) = REPLACE(REPLACE(N'[{"session":"T-4","seq":8,"logger":"@K","time":"2099-01-01T10:00:25","utc":"2099-01-01T08:00:25Z",
  "channels":[{"ch":4,"sensor":"@S","raw":21.7}]}]', N'@K', @Later), N'@S', @SensorMaba);
DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @LaterScans, @Apply = 1;
INSERT @Out SELECT N'7d cycle deleted after the Send: a late logger added, the Send''s ranges kept', N'1 | 1 | 1',
    CONCAT((SELECT Relinked FROM #R), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Later), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Logger));

/* a Send again replaces it all: with no live cycle, nothing */
DELETE #G;
INSERT INTO #G EXEC dbo.LinkCalibrationReportSamples @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Line, @Apply = 1;
INSERT @Out SELECT N'7 sent again with its cycle deleted: the link is cleared', N'0 | 0',
    CONCAT((SELECT COUNT(*) FROM #G WHERE LoggerKey = @Logger), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Line AND LoggerKey = @Logger));
/* 7f. a Send of a device with no cycle freezes [] (review of #131: NULL would mean "not frozen yet") */
DELETE #G;
INSERT INTO #G EXEC dbo.LinkCalibrationReportSamples @LoggedInUserEmail = @Email, @OrderDetailsItemId = -1012, @Apply = 1;
INSERT @Out SELECT N'7f a device with no cycle: frozen as [] | [], nothing linked', N'[] | [] | 0',
    (SELECT CONCAT(Windows, N' | ', Sensors, N' | ', (SELECT COUNT(*) FROM #G)) FROM dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = -1012);

/* 9. a station window in UTC: the repeated hour (Israel, 25 Oct 2026 01:00-02:00) is covered at both edges.
      MBA-1020: nothing calls dbo.fnStationWindowUtc any more (cycles are UTC); kept while the function is. */
INSERT @Out SELECT N'9 a window that ends in the repeated hour ends on its second pass', N'2026-10-24 22:00:00.000 - 2026-10-24 23:30:00.000',
    (SELECT CONCAT(CONVERT(VARCHAR(23), FromUtc, 121), N' - ', CONVERT(VARCHAR(23), ToUtc, 121))
     FROM dbo.fnStationWindowUtc('2026-10-25T01:00:00', '2026-10-25T01:30:00'));
INSERT @Out SELECT N'9 a window that starts in it starts on its first pass', N'2026-10-24 22:30:00.000 - 2026-10-25 01:00:00.000',
    (SELECT CONCAT(CONVERT(VARCHAR(23), FromUtc, 121), N' - ', CONVERT(VARCHAR(23), ToUtc, 121))
     FROM dbo.fnStationWindowUtc('2026-10-25T01:30:00', '2026-10-25T03:00:00'));
INSERT @Out SELECT N'9 an ordinary window: winter and summer', N'2026-12-14 08:00:00.000 - 2026-07-01 07:00:00.000',
    CONCAT((SELECT CONVERT(VARCHAR(23), FromUtc, 121) FROM dbo.fnStationWindowUtc('2026-12-14T10:00:00', '2026-12-14T11:00:00')), N' - ',
           (SELECT CONVERT(VARCHAR(23), ToUtc, 121) FROM dbo.fnStationWindowUtc('2026-07-01T09:00:00', '2026-07-01T10:00:00')));

IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* Refusals run outside the transaction: the procedures run with XACT_ABORT ON, so a THROW inside it
   would doom it. They are refused before anything is written. */
/* 6. refusals */
DECLARE @Bad TABLE (Name NVARCHAR(60), Json NVARCHAR(MAX));
INSERT @Bad VALUES
 (N'utc without Z', N'[{"session":"T","seq":1,"logger":"L","time":"2099-01-01T10:00:00","utc":"2099-01-01T08:00:00","channels":[{"ch":1,"raw":1}]}]'),
 (N'time with a zone', N'[{"session":"T","seq":1,"logger":"L","time":"2099-01-01T10:00:00+02:00","utc":"2099-01-01T08:00:00Z","channels":[{"ch":1,"raw":1}]}]'),
 (N'no raw and no flag', N'[{"session":"T","seq":1,"logger":"L","time":"2099-01-01T10:00:00","utc":"2099-01-01T08:00:00Z","channels":[{"ch":1,"raw":null}]}]'),
 (N'unknown flag', N'[{"session":"T","seq":1,"logger":"L","time":"2099-01-01T10:00:00","utc":"2099-01-01T08:00:00Z","channels":[{"ch":1,"raw":null,"flag":"X"}]}]'),
 (N'no logger', N'[{"session":"T","seq":1,"time":"2099-01-01T10:00:00","utc":"2099-01-01T08:00:00Z","channels":[{"ch":1,"raw":1}]}]'),
 (N'no channels', N'[{"session":"T","seq":1,"logger":"L","time":"2099-01-01T10:00:00","utc":"2099-01-01T08:00:00Z"}]'),
 (N'not an array', N'{"session":"T"}');
DECLARE @Name NVARCHAR(60), @Json NVARCHAR(MAX), @Refused NVARCHAR(MAX) = N'';
DECLARE bad CURSOR LOCAL FAST_FORWARD FOR SELECT Name, Json FROM @Bad;
OPEN bad;
FETCH NEXT FROM bad INTO @Name, @Json;
WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        /* a dry run: validation comes first, and a regression writes nothing (review of #131) */
        DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Json, @Apply = 0;
        SET @Refused += @Name + N': accepted; ';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() <> 51000 SET @Refused += @Name + N': ' + ERROR_MESSAGE() + N'; ';
    END CATCH
    FETCH NEXT FROM bad INTO @Name, @Json;
END
CLOSE bad; DEALLOCATE bad;
INSERT @Out SELECT N'6 malformed input refused with 51000', N'', @Refused;
BEGIN TRY
    DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = N'nobody@nowhere.invalid', @Samples = @Two;
    SET @Error = N'accepted';
END TRY
BEGIN CATCH
    SET @Error = CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH
INSERT @Out SELECT N'6 an unknown user is refused', N'51000 Unknown user.', @Error;

INSERT @Out SELECT N'8 rolled back: nothing left', N'0 | 0',
    CONCAT((SELECT COUNT(*) FROM dbo.CalibrationSamples WHERE LoggerKey IN (@Logger, @Other, @Late, @Later)), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE LoggerKey IN (@Logger, @Other, @Late, @Later)));

SELECT Test, Expected, Actual, Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END
FROM @Out ORDER BY Seq;
