/*
    MBA-1012 6a: dbo.SaveCalibrationSamples and dbo.SaveCalibrationReportSampleRanges.
                                                                            Writes and rolls back.

    - A dry run inserts nothing and says what it would insert; the real run inserts it.
    - Sending the same scans again inserts nothing (they are already there); a scan sent twice in one
      chunk counts once.
    - A stored row sent again with another value is a conflict: counted, listed, and the stored row kept.
    - Malformed input is refused with 51000.
    - A report's sample ranges are saved as a set (a second save replaces it), each answered with the
      scans and channel rows the server holds in it; overlapping ranges of one logger are refused.

    Run on STAGE:
        Invoke-CalibratorStageSqlFile.ps1 -Path database\tests\Test-CalibrationSamples.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;  /* a refusal must not end the script */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(400), Actual NVARCHAR(400));
DROP TABLE IF EXISTS #R;
CREATE TABLE #R (Received INT, Inserted INT, WouldInsert INT, AlreadyThere INT, Conflicts INT, ConflictSamples NVARCHAR(MAX));
DROP TABLE IF EXISTS #G;
CREATE TABLE #G (LoggerKey NVARCHAR(64), FromUtc DATETIME2(3), ToUtc DATETIME2(3), Outcome VARCHAR(10),
                 ScansOnServer INT, RowsOnServer INT);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID);
DECLARE @Logger NVARCHAR(64) = N'TEST-' + LEFT(CONVERT(NVARCHAR(36), NEWID()), 8);
DECLARE @Item INT = -1012;   /* no real device: the ranges table has no foreign key */
DECLARE @Error NVARCHAR(400);

IF @Email IS NULL
BEGIN
    SELECT Test = N'0 prerequisites', Expected = N'a user', Actual = N'none', Result = N'FAIL';
    RETURN;
END

/* two scans, the second with channel 12 disconnected */
DECLARE @Two NVARCHAR(MAX) = REPLACE(N'[
 {"session":"T-1","seq":10,"logger":"@L","serial":"FLUKE,2625A","time":"2099-01-01T10:00:00.500","utc":"2099-01-01T08:00:00.500Z",
  "channels":[{"ch":11,"sensor":"31-98","raw":22.1,"value":22.23362,"units":"Celsius","flag":null},
              {"ch":12,"sensor":"31-98","raw":22.2,"value":22.33,"units":"Celsius","flag":null}]},
 {"session":"T-1","seq":11,"logger":"@L","serial":"FLUKE,2625A","time":"2099-01-01T10:00:30.500","utc":"2099-01-01T08:00:30.500Z",
  "channels":[{"ch":11,"sensor":"31-98","raw":22.1,"value":22.23362,"units":"Celsius","flag":null},
              {"ch":12,"sensor":"31-98","raw":null,"value":null,"units":"Celsius","flag":"D"}]}]', N'@L', @Logger);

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

/* 7. a report's sample ranges */
DECLARE @Ranges NVARCHAR(MAX) = REPLACE(N'[{"logger":"@L","fromUtc":"2099-01-01T08:00:00.000Z","toUtc":"2099-01-01T08:00:59.000Z"},
                                           {"logger":"@L","fromUtc":"2099-01-01T08:00:59.000Z","toUtc":"2099-01-01T09:00:00.000Z"}]', N'@L', @Logger);
INSERT INTO #G EXEC dbo.SaveCalibrationReportSampleRanges @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
     @MbaReportNumber = N'9999999\1', @Ranges = @Ranges;
INSERT @Out SELECT N'7 dry run: answered, nothing saved', N'WouldSave | 0 rows',
    CONCAT((SELECT TOP (1) Outcome FROM #G), N' | ', (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Item), N' rows');
DELETE #G;
INSERT INTO #G EXEC dbo.SaveCalibrationReportSampleRanges @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
     @MbaReportNumber = N'9999999\1', @Ranges = @Ranges, @Apply = 1;
INSERT @Out SELECT N'7 saved: 2 ranges; the first holds 2 scans and 4 channel rows', N'2 rows | 2 scans | 4 rows | 1 scans | 1 rows',
    CONCAT((SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Item), N' rows | ',
           (SELECT ScansOnServer FROM #G WHERE FromUtc = '2099-01-01T08:00:00'), N' scans | ',
           (SELECT RowsOnServer FROM #G WHERE FromUtc = '2099-01-01T08:00:00'), N' rows | ',
           (SELECT ScansOnServer FROM #G WHERE FromUtc = '2099-01-01T08:00:59'), N' scans | ',
           (SELECT RowsOnServer FROM #G WHERE FromUtc = '2099-01-01T08:00:59'), N' rows');
DELETE #G;
INSERT INTO #G EXEC dbo.SaveCalibrationReportSampleRanges @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
     @Ranges = N'[]', @Apply = 1;
INSERT @Out SELECT N'7 an empty set clears the device''s ranges', N'0', CONVERT(NVARCHAR(10), (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Item));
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
        DELETE #R; INSERT INTO #R EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = @Email, @Samples = @Json, @Apply = 1;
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

BEGIN TRY
    DELETE #G;
    INSERT INTO #G EXEC dbo.SaveCalibrationReportSampleRanges @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
         @Ranges = N'[{"logger":"L","fromUtc":"2099-01-01T08:00:00Z","toUtc":"2099-01-01T09:00:00Z"},
                      {"logger":"L","fromUtc":"2099-01-01T08:30:00Z","toUtc":"2099-01-01T10:00:00Z"}]', @Apply = 1;
    SET @Error = N'accepted';
END TRY
BEGIN CATCH
    SET @Error = CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH
INSERT @Out SELECT N'7 overlapping ranges of one logger are refused', N'51000 Ranges of one logger must not overlap.', @Error;


INSERT @Out SELECT N'8 rolled back: nothing left', N'0 | 0',
    CONCAT((SELECT COUNT(*) FROM dbo.CalibrationSamples WHERE LoggerKey = @Logger), N' | ',
           (SELECT COUNT(*) FROM dbo.CalibrationReportSampleRanges WHERE OrderDetailsItemId = @Item));

SELECT Test, Expected, Actual, Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END
FROM @Out ORDER BY Seq;
