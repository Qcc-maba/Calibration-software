/*
    MBA-634: dbo.SaveCalibrationManualReadings and dbo.fnReportManualReadings.
                                                                            Writes and rolls back.

    - A dry run writes nothing and says what it would insert; the real run inserts it.
    - The same readings sent again change nothing; an older version never overwrites a newer one; a
      newer version (an edit, a delete) replaces the row.
    - Two versions of one reading in one call: the newest is kept.
    - A reading without what it needs, and input that is not a list, are refused with 51000.
    - A report's manual readings are the device's readings inside the windows its Send froze; a deleted
      reading and one outside the windows are left out; before the Send there are none.

    Run on the local copy first:
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-CalibrationManualReadings.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;  /* a refusal must not end the script */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(400), Actual NVARCHAR(400));
DROP TABLE IF EXISTS #R;
CREATE TABLE #R (Received INT, Inserted INT, Updated INT, Unchanged INT, WouldInsert INT, WouldUpdate INT);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email LIKE N'%@%' ORDER BY ID);
DECLARE @Line INT = -634;  /* no such device line: nothing real is touched, and the rows are rolled back */
DECLARE @R1 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R2 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R3 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @Error NVARCHAR(400);

IF @Email IS NULL
BEGIN
    SELECT Test = N'0 prerequisites', Expected = N'a user', Actual = N'none', Result = N'FAIL';
    RETURN;
END

DECLARE @Template NVARCHAR(MAX) = N'{"readingId":"@ID","orderDetailsItemId":@LINE,"master":"31-98","channel":@CH,"point":"P@CH",
 "time":"2099-01-01T10:@MM:00","utc":"2099-01-01T08:@MM:00Z","value":@V,"corrected":@C,"correction":"certificate",
 "units":"°C","deleted":@DEL,"session":"T-634","seq":@SEQ,"changedUtc":"2099-01-01T08:@MM:0@S.000Z"}';

DECLARE @One NVARCHAR(MAX), @Two NVARCHAR(MAX), @Three NVARCHAR(MAX), @Batch NVARCHAR(MAX);
SET @One   = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@Template, N'@ID', @R1), N'@LINE', @Line), N'@CH', N'1'), N'@MM', N'30'), N'@V', N'20.1'), N'@C', N'20.0'), N'@DEL', N'false'), N'@SEQ', N'10');
SET @One   = REPLACE(@One, N'@S', N'1');
SET @Two   = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@Template, N'@ID', @R2), N'@LINE', @Line), N'@CH', N'2'), N'@MM', N'40'), N'@V', N'20.3'), N'@C', N'20.2'), N'@DEL', N'false'), N'@SEQ', N'11');
SET @Two   = REPLACE(@Two, N'@S', N'1');
SET @Three = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@Template, N'@ID', @R3), N'@LINE', @Line), N'@CH', N'1'), N'@MM', N'59'), N'@V', N'25.0'), N'@C', N'24.9'), N'@DEL', N'false'), N'@SEQ', N'12');
SET @Three = REPLACE(@Three, N'@S', N'1');
SET @Batch = N'[' + @One + N',' + @Two + N',' + @Three + N']';

BEGIN TRANSACTION;

/* 1 dry run */
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Batch, @Apply = 0;
INSERT @Out SELECT N'1 dry run says what it would insert', N'3/0/3', CONCAT(Received, N'/', Inserted, N'/', WouldInsert) FROM #R;
INSERT @Out SELECT N'1 dry run writes nothing', N'0', CONVERT(NVARCHAR(10), COUNT(*)) FROM dbo.CalibrationManualReadings WHERE OrderDetailsItemId = @Line;
DELETE #R;

/* 2 real run */
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Batch, @Apply = 1;
INSERT @Out SELECT N'2 inserts the three readings', N'3/3/0/0', CONCAT(Received, N'/', Inserted, N'/', Updated, N'/', Unchanged) FROM #R;
INSERT @Out SELECT N'2 keeps raw, corrected and both times', N'20.1/20/2099-01-01 10:30:00/2099-01-01 08:30:00',
       CONCAT(RawValue, N'/', Value, N'/', CONVERT(NVARCHAR(19), ReadingTimeLocal, 120), N'/', CONVERT(NVARCHAR(19), ReadingTimeUtc, 120))
FROM dbo.CalibrationManualReadings WHERE ReadingId = @R1;
DELETE #R;

/* 3 the same again */
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Batch, @Apply = 1;
INSERT @Out SELECT N'3 sent again: nothing changes', N'0/0/3', CONCAT(Inserted, N'/', Updated, N'/', Unchanged) FROM #R;
DELETE #R;

/* 4 an edit (newer), then an older version of it */
DECLARE @Edit NVARCHAR(MAX) = N'[' + REPLACE(REPLACE(REPLACE(@One, N'"value":20.1', N'"value":20.2'), N'"seq":10', N'"seq":20'), N'08:30:01.000Z', N'08:31:05.000Z') + N']';
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Edit, @Apply = 1;
INSERT @Out SELECT N'4 a newer version replaces the row', N'1/20.2', CONCAT(Updated, N'/', (SELECT RawValue FROM dbo.CalibrationManualReadings WHERE ReadingId = @R1)) FROM #R;
DELETE #R;
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Batch, @Apply = 1;
INSERT @Out SELECT N'4 an older version does not overwrite it', N'0/20.2', CONCAT(Updated, N'/', (SELECT RawValue FROM dbo.CalibrationManualReadings WHERE ReadingId = @R1)) FROM #R;
DELETE #R;

/* 5 a delete, and two versions in one call */
DECLARE @Deleted NVARCHAR(MAX) = REPLACE(REPLACE(REPLACE(@Two, N'"deleted":false', N'"deleted":true'), N'"seq":11', N'"seq":30'), N'08:40:01.000Z', N'08:45:00.000Z');
DECLARE @Pair NVARCHAR(MAX) = N'[' + @Two + N',' + @Deleted + N']';
INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = @Pair, @Apply = 1;
INSERT @Out SELECT N'5 the newest of two versions is kept (the delete)', N'2/1/1',
       CONCAT(Received, N'/', Updated, N'/', (SELECT CONVERT(INT, IsDeleted) FROM dbo.CalibrationManualReadings WHERE ReadingId = @R2)) FROM #R;
DELETE #R;

/* 7 the report's readings */
INSERT @Out SELECT N'7 none before the Send', N'0', CONVERT(NVARCHAR(10), COUNT(*)) FROM dbo.fnReportManualReadings(@Line);
DELETE dbo.CalibrationReportSampleLinks WHERE OrderDetailsItemId = @Line;
INSERT dbo.CalibrationReportSampleLinks (OrderDetailsItemId, MbaReportNumber, Windows, WindowsFromUtc, WindowsToUtc)
VALUES (@Line, N'T-634', N'[{"fromUtc":"2099-01-01T08:00:00","toUtc":"2099-01-01T08:50:00"}]', '2099-01-01T08:00:00', '2099-01-01T08:50:00');
INSERT @Out SELECT N'7 inside the windows, not deleted', N'1:' + @R1,
       CONCAT(COUNT(*), N':', MIN(ReadingId)) FROM dbo.fnReportManualReadings(@Line);

ROLLBACK TRANSACTION;

/* refused before anything is written: run outside the transaction, which a THROW under XACT_ABORT would doom */
/* 6 refusals */
SET @Error = NULL;
BEGIN TRY
    INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = N'{"readingId":"x"}', @Apply = 1;
END TRY BEGIN CATCH SET @Error = CONCAT(ERROR_NUMBER(), N'') END CATCH;
INSERT @Out VALUES (N'6 input that is not a list is refused', N'51000', @Error);
SET @Error = NULL;
BEGIN TRY
    INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = @Email, @Readings = N'[{"readingId":"x","orderDetailsItemId":1}]', @Apply = 1;
END TRY BEGIN CATCH SET @Error = CONCAT(ERROR_NUMBER(), N'') END CATCH;
INSERT @Out VALUES (N'6 a reading without its fields is refused', N'51000', @Error);
SET @Error = NULL;
BEGIN TRY
    INSERT #R EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = N'nobody@example.invalid', @Readings = @Batch, @Apply = 1;
END TRY BEGIN CATCH SET @Error = CONCAT(ERROR_NUMBER(), N'') END CATCH;
INSERT @Out VALUES (N'6 an unknown user is refused', N'51000', @Error);


SELECT Test, Expected, Actual, Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END
FROM @Out ORDER BY Seq;
