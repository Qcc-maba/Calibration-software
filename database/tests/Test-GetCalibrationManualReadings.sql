/*
    MBA-1132: dbo.GetCalibrationManualReadings.                              Writes and rolls back.

    - A line with no readings returns no rows.
    - A line's readings come back oldest first, a deleted one left out, another line's never.
    - Two readings at the same moment come back in reading id order.
    - The times are text in the journal's format: local 'yyyy-mm-ddThh:mi:ss', UTC with Z; ChangedUtc
      always with milliseconds.
    - Raw and corrected values, a NULL corrected value, the master, channel, point, session and seq come back as saved.

    Run on a local copy first:
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-GetCalibrationManualReadings.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;   /* review of #183: an error rolls the test rows back instead of leaving the transaction open */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(400), Actual NVARCHAR(400));
DROP TABLE IF EXISTS #G;
CREATE TABLE #G
(
    ReadingId NVARCHAR(64), MasterMabaId NVARCHAR(64), Channel SMALLINT, PointName NVARCHAR(100),
    ReadingTimeLocal VARCHAR(19), ReadingTimeUtc VARCHAR(20), RawValue FLOAT, Value FLOAT, Correction VARCHAR(20),
    Units NVARCHAR(30), SessionId NVARCHAR(64), Seq BIGINT, ChangedUtc VARCHAR(24), RowNo INT IDENTITY
);

DECLARE @Line INT = -1132;   /* no such device line: nothing real is read, and the rows are rolled back */
DECLARE @Other INT = -1133;
DECLARE @R1 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R2 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R3 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R4 NVARCHAR(64) = N'TEST-' + CONVERT(NVARCHAR(36), NEWID());
/* same moment: A sorts before B */
DECLARE @R5 NVARCHAR(64) = N'TEST-A-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @R6 NVARCHAR(64) = N'TEST-B-' + CONVERT(NVARCHAR(36), NEWID());
DECLARE @Tie INT = -1134;

BEGIN TRANSACTION;

/* 1 nothing saved */
INSERT #G (ReadingId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc, RawValue, Value, Correction, Units, SessionId, Seq, ChangedUtc)
EXEC dbo.GetCalibrationManualReadings @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'1 a line with no readings returns no rows', N'0', CONVERT(NVARCHAR(10), COUNT(*)) FROM #G;
DELETE #G;

/* saved out of order: R2 is the later one, R1 the earlier, R3 deleted, R4 another line's */
INSERT dbo.CalibrationManualReadings
    (ReadingId, OrderDetailsItemId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc,
     RawValue, Value, Correction, Units, IsDeleted, SessionId, Seq, ChangedUtc)
VALUES
    (@R2, @Line,  N'31-98', 2, N'P2', '2099-01-01T10:40:00', '2099-01-01T08:40:00', 20.3, NULL,  'noCertificate', N'C', 0, N'T-1132', 11, '2099-01-01T08:40:01.250'),
    (@R1, @Line,  N'31-98', 1, N'P1', '2099-01-01T10:30:00', '2099-01-01T08:30:00', 20.1, 20.0,  'certificate',   N'C', 0, N'T-1132', 10, '2099-01-01T08:30:01.000'),
    (@R3, @Line,  N'31-98', 1, N'P1', '2099-01-01T10:35:00', '2099-01-01T08:35:00', 99.0, 99.0,  'certificate',   N'C', 1, N'T-1132', 12, '2099-01-01T08:36:00.000'),
    (@R4, @Other, N'31-98', 1, N'P1', '2099-01-01T10:20:00', '2099-01-01T08:20:00', 18.0, 18.0,  'certificate',   N'C', 0, N'T-1132', 13, '2099-01-01T08:20:01.000');

/* 2 the line's readings */
INSERT #G (ReadingId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc, RawValue, Value, Correction, Units, SessionId, Seq, ChangedUtc)
EXEC dbo.GetCalibrationManualReadings @OrderDetailsItemId = @Line;
INSERT @Out SELECT N'2 the line''s two standing readings, deleted and other line left out', N'2', CONVERT(NVARCHAR(10), COUNT(*)) FROM #G;
INSERT @Out SELECT N'2 oldest first', N'1:' + @R1 + N' 2:' + @R2,
       CONCAT(N'1:', (SELECT ReadingId FROM #G WHERE RowNo = (SELECT MIN(RowNo) FROM #G)),
              N' 2:', (SELECT ReadingId FROM #G WHERE RowNo = (SELECT MAX(RowNo) FROM #G)));
INSERT @Out SELECT N'2 times as text: local, UTC with Z, changed with Z',
       N'2099-01-01T10:30:00/2099-01-01T08:30:00Z/2099-01-01T08:30:01.000Z',
       CONCAT(ReadingTimeLocal, N'/', ReadingTimeUtc, N'/', ChangedUtc) FROM #G WHERE ReadingId = @R1;
INSERT @Out SELECT N'2 values, master, channel, point, session, seq as saved',
       N'20.1/20/certificate/31-98/1/P1/T-1132/10',
       CONCAT(RawValue, N'/', Value, N'/', Correction, N'/', MasterMabaId, N'/', Channel, N'/', PointName, N'/', SessionId, N'/', Seq)
FROM #G WHERE ReadingId = @R1;
INSERT @Out SELECT N'2 no corrected value comes back as NULL', N'NULL/noCertificate/2099-01-01T08:40:01.250Z',
       CONCAT(COALESCE(CONVERT(NVARCHAR(30), Value), N'NULL'), N'/', Correction, N'/', ChangedUtc) FROM #G WHERE ReadingId = @R2;
DELETE #G;

/* 3 two positions read at the same moment, saved B first: the reading id breaks the tie */
INSERT dbo.CalibrationManualReadings
    (ReadingId, OrderDetailsItemId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc,
     RawValue, Value, Correction, Units, IsDeleted, SessionId, Seq, ChangedUtc)
VALUES
    (@R6, @Tie, N'31-98', 2, N'P2', '2099-01-01T10:50:00', '2099-01-01T08:50:00', 20.2, 20.1, 'certificate', N'C', 0, N'T-1132', 15, '2099-01-01T08:50:01.000'),
    (@R5, @Tie, N'31-98', 1, N'P1', '2099-01-01T10:50:00', '2099-01-01T08:50:00', 20.4, 20.3, 'certificate', N'C', 0, N'T-1132', 14, '2099-01-01T08:50:01.000');
INSERT #G (ReadingId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc, RawValue, Value, Correction, Units, SessionId, Seq, ChangedUtc)
EXEC dbo.GetCalibrationManualReadings @OrderDetailsItemId = @Tie;
INSERT @Out SELECT N'3 same moment: by reading id', N'1:' + @R5 + N' 2:' + @R6,
       CONCAT(N'1:', (SELECT ReadingId FROM #G WHERE RowNo = (SELECT MIN(RowNo) FROM #G)),
              N' 2:', (SELECT ReadingId FROM #G WHERE RowNo = (SELECT MAX(RowNo) FROM #G)));

ROLLBACK TRANSACTION;

SELECT Test, Expected, Actual, Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END
FROM @Out ORDER BY Seq;
