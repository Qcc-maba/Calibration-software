/*
    Tests for dbo.ImportInstrumentPrecisionFromKyulan                                   MBA-843
    ---------------------------------------------------------------------------------------------
    Builds its own fixture inside a transaction and rolls everything back. Anything other than
    PASS is a failure. kyulan is replaced by @SourceJson, so no linked server is needed.

    Fixture (all ZZ-843...):
      ZZ-843-A    plain device                       kyulan ZZ-843-A    1/2
      ZZ-843/5    device written with a slash        kyulan ZZ-843-5    0/3
      ZZ-843-7    exact device  } both answer to     kyulan ZZ-843-7    2/4
      ZZ-843/7    slash device  } ZZ-843-7
      ZZ-843M     merged device, ranges degC (old number ZZ-843M-1) and percent RH (ZZ-843M-2)
                                                     kyulan ZZ-843M-1   1/2,  ZZ-843M-2  1/3
      ZZ-843-BAD  device                             kyulan             18/18 (invalid)
      ZZ-843-D    device                             kyulan twice: removed 0/1, active 2/3
      ZZ-843-N    device already 1/2                 kyulan             0/NULL
      ZZ-843-H    device already 3/3                 kyulan             2/NULL  (2 <= 3: allowed)
      ZZ-843-Q    device                             kyulan twice: removed 1/2, active with none
      ZZ-843P-1   merged device that kept its own number (MBA-1019 @Pairs, PR #167 review): degC
                  range with NO old number, percent RH range with old number ZZ-843P-2
                                                     kyulan ZZ-843P-1  2/3,  ZZ-843P-2  1/4

      1  exact number -> device row
      2  slash form -> device row
      3  exact device wins; the slash twin is untouched
      4  merged device: each range gets its own record's values
      5  merged device row = temperature range's default, highest of all its ranges
      6  fnMeasurementDeviceRanges returns the range values
      7  out-of-range values are skipped and counted
      8  duplicate kyulan number: the active record wins
      9  a NULL in kyulan does not erase a value
     10  summary counters of the first run
     11  second run changes nothing (idempotent)
     12  an active record without precision is not replaced by a removed record's values
     13  a device that kept its own number: its degC range (no old number) gets the device
         number's values, its RH range its old number's (PR #167 review)
     14  that device's row: degC default, highest of its ranges
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(200), Result NVARCHAR(10));
DECLARE @Snap TABLE (Test INT, Actual NVARCHAR(200), Pass BIT);
DECLARE @Sum TABLE (Mode VARCHAR(20), KyulanWithPrecision INT, KyulanInvalid INT, KyulanMatched INT,
                    MatchedByRange INT, MatchedByExact INT, MatchedBySlash INT,
                    RangesChanged INT, DevicesChanged INT, SkippedConflicts INT);

DECLARE @DegC INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @Rh   INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);

IF @DegC IS NULL OR @Rh IS NULL
   OR COL_LENGTH('dbo.MeasurementDevices', 'DefaultDecimalPlaces') IS NULL
   -- MBA-1019's objects: the importer needs them (not on PROD as of 2026-12-06)
   OR OBJECT_ID('dbo.MeasurementDeviceRanges', 'U') IS NULL
   OR OBJECT_ID('dbo.fnDeviceForMabaId') IS NULL
   OR EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-843%')
BEGIN
    SELECT Seq = 0, Test = N'fixture', Expected = N'quantities, columns + MBA-1019 deployed, no ZZ-843', Actual = N'missing or busy', Result = N'SKIP';
    RETURN;
END;

DECLARE @A INT, @S5 INT, @E7 INT, @S7 INT, @M INT, @Bad INT, @D INT, @N INT, @H INT, @Q INT, @RC INT, @RR INT,
        @P INT, @PC INT, @PR INT;

DECLARE @Json NVARCHAR(MAX) = N'[
  {"MabaID":"ZZ-843-A",  "DefaultPrecision":1,  "HighestPrecision":2},
  {"MabaID":"ZZ-843-5",  "DefaultPrecision":0,  "HighestPrecision":3},
  {"MabaID":"ZZ-843-7",  "DefaultPrecision":2,  "HighestPrecision":4},
  {"MabaID":"ZZ-843M-1", "DefaultPrecision":1,  "HighestPrecision":2},
  {"MabaID":"ZZ-843M-2", "DefaultPrecision":1,  "HighestPrecision":3},
  {"MabaID":"ZZ-843-BAD","DefaultPrecision":18, "HighestPrecision":18},
  {"MabaID":"ZZ-843-D",  "DefaultPrecision":0,  "HighestPrecision":1, "Removed":"2020-01-01", "Added":"2025-01-01"},
  {"MabaID":"ZZ-843-D",  "DefaultPrecision":2,  "HighestPrecision":3, "Added":"2019-01-01"},
  {"MabaID":"ZZ-843-N",  "DefaultPrecision":0},
  {"MabaID":"ZZ-843-H",  "DefaultPrecision":2},
  {"MabaID":"ZZ-843-Q",  "DefaultPrecision":1,  "HighestPrecision":2, "Removed":"2020-01-01", "Added":"2025-01-01"},
  {"MabaID":"ZZ-843-Q",  "Added":"2019-01-01"},
  {"MabaID":"ZZ-843P-1", "DefaultPrecision":2,  "HighestPrecision":3},
  {"MabaID":"ZZ-843P-2", "DefaultPrecision":1,  "HighestPrecision":4}
]';

BEGIN TRAN;

INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843-A', 0, 1, SYSUTCDATETIME());   SET @A = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843/5', 0, 1, SYSUTCDATETIME());   SET @S5 = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843-7', 0, 1, SYSUTCDATETIME());   SET @E7 = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843/7', 0, 1, SYSUTCDATETIME());   SET @S7 = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, MeasurementId, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843M', @DegC, 0, 1, SYSUTCDATETIME()); SET @M = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843-BAD', 0, 1, SYSUTCDATETIME()); SET @Bad = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843-D', 0, 1, SYSUTCDATETIME());   SET @D = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate, DefaultDecimalPlaces, HighestDecimalPlaces)
VALUES (N'ZZ-843-N', 0, 1, SYSUTCDATETIME(), 1, 2); SET @N = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate, DefaultDecimalPlaces, HighestDecimalPlaces)
VALUES (N'ZZ-843-H', 0, 1, SYSUTCDATETIME(), 3, 3); SET @H = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843-Q', 0, 1, SYSUTCDATETIME());   SET @Q = SCOPE_IDENTITY();

INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, LegacyMabaID) VALUES (@M, @DegC, N'ZZ-843M-1'); SET @RC = SCOPE_IDENTITY();
INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, LegacyMabaID) VALUES (@M, @Rh,   N'ZZ-843M-2'); SET @RR = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, MeasurementId, IsDeleted, DisplayToCoordinator, CreateDate) VALUES (N'ZZ-843P-1', @DegC, 0, 1, SYSUTCDATETIME()); SET @P = SCOPE_IDENTITY();
INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, LegacyMabaID) VALUES (@P, @DegC, NULL);          SET @PC = SCOPE_IDENTITY();
INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, LegacyMabaID) VALUES (@P, @Rh,   N'ZZ-843P-2'); SET @PR = SCOPE_IDENTITY();

INSERT @Sum EXEC dbo.ImportInstrumentPrecisionFromKyulan @Apply = 1, @SourceJson = @Json;

DECLARE @V TABLE (Id INT, Kind CHAR(1), Dp NVARCHAR(10));
INSERT @V SELECT ID, 'D', CONCAT(ISNULL(CAST(DefaultDecimalPlaces AS NVARCHAR(2)), N'-'), N'/', ISNULL(CAST(HighestDecimalPlaces AS NVARCHAR(2)), N'-'))
FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-843%';
INSERT @V SELECT MeasurementDeviceRangeId, 'R', CONCAT(ISNULL(CAST(DefaultDecimalPlaces AS NVARCHAR(2)), N'-'), N'/', ISNULL(CAST(HighestDecimalPlaces AS NVARCHAR(2)), N'-'))
FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId IN (@M, @P);

INSERT @Snap SELECT 1, Dp, IIF(Dp = N'1/2', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @A;
INSERT @Snap SELECT 2, Dp, IIF(Dp = N'0/3', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @S5;
INSERT @Snap SELECT 3, CONCAT((SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @E7), N', slash ', (SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @S7)),
       IIF((SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @E7) = N'2/4' AND (SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @S7) = N'-/-', 1, 0);
INSERT @Snap SELECT 4, CONCAT(N'degC ', (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @RC), N', RH ', (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @RR)),
       IIF((SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @RC) = N'1/2' AND (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @RR) = N'1/3', 1, 0);
INSERT @Snap SELECT 5, Dp, IIF(Dp = N'1/3', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @M;
INSERT @Snap SELECT 6, CONCAT(COUNT(*), N' ranges, ', SUM(IIF(MeasurementId = @Rh AND HighestDecimalPlaces = 3, 1, 0)), N' RH with highest 3'),
       IIF(COUNT(*) = 2 AND SUM(IIF(MeasurementId = @Rh AND HighestDecimalPlaces = 3, 1, 0)) = 1, 1, 0)
FROM dbo.fnMeasurementDeviceRanges(@M);
INSERT @Snap SELECT 7, CONCAT((SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @Bad), N', invalid ', KyulanInvalid),
       IIF((SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @Bad) = N'-/-' AND KyulanInvalid = 1, 1, 0) FROM @Sum;
INSERT @Snap SELECT 8, Dp, IIF(Dp = N'2/3', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @D;
INSERT @Snap SELECT 9, CONCAT(N'N ', (SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @N), N', H ', (SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @H)),
       IIF((SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @N) = N'0/2' AND (SELECT Dp FROM @V WHERE Kind = 'D' AND Id = @H) = N'2/3', 1, 0);
INSERT @Snap SELECT 10, CONCAT(N'range ', MatchedByRange, N', exact ', MatchedByExact, N', slash ', MatchedBySlash,
                               N'; ranges ', RangesChanged, N', devices ', DevicesChanged),
       IIF(MatchedByRange = 4 AND MatchedByExact = 5 AND MatchedBySlash = 1 AND RangesChanged = 4 AND DevicesChanged = 8, 1, 0)
FROM @Sum;
INSERT @Snap SELECT 12, Dp, IIF(Dp = N'-/-', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @Q;
INSERT @Snap SELECT 13, CONCAT(N'degC ', (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @PC), N', RH ', (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @PR)),
       IIF((SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @PC) = N'2/3' AND (SELECT Dp FROM @V WHERE Kind = 'R' AND Id = @PR) = N'1/4', 1, 0);
INSERT @Snap SELECT 14, Dp, IIF(Dp = N'2/4', 1, 0) FROM @V WHERE Kind = 'D' AND Id = @P;

DELETE @Sum;
INSERT @Sum EXEC dbo.ImportInstrumentPrecisionFromKyulan @Apply = 1, @SourceJson = @Json;
INSERT @Snap SELECT 11, CONCAT(N'ranges ', RangesChanged, N', devices ', DevicesChanged),
       IIF(RangesChanged = 0 AND DevicesChanged = 0, 1, 0) FROM @Sum;

ROLLBACK TRAN;

INSERT @Out (Test, Expected, Actual, Result)
SELECT t.Name, t.Expected, ISNULL(s.Actual, N'(no row)'), IIF(s.Pass = 1, N'PASS', N'FAIL')
FROM (VALUES (1, N'1 exact number -> device', N'1/2'),
             (2, N'2 slash form ZZ-843/5 <- ZZ-843-5', N'0/3'),
             (3, N'3 exact device wins, slash twin untouched', N'2/4, slash -/-'),
             (4, N'4 merged device: each range its own record', N'degC 1/2, RH 1/3'),
             (5, N'5 merged row: degC default, highest of ranges', N'1/3'),
             (6, N'6 fnMeasurementDeviceRanges returns them', N'2 ranges, 1 RH with highest 3'),
             (7, N'7 18/18 skipped and counted', N'-/-, invalid 1'),
             (8, N'8 duplicate number: active record wins', N'2/3'),
             (9, N'9 NULL in kyulan does not erase', N'N 0/2, H 2/3'),
             (10, N'10 first-run counters', N'range 4, exact 5, slash 1; ranges 4, devices 8'),
             (11, N'11 second run changes nothing', N'ranges 0, devices 0'),
             (12, N'12 active record without precision wins', N'-/-'),
             (13, N'13 kept-number device: degC range by its own number', N'degC 2/3, RH 1/4'),
             (14, N'14 kept-number device row: degC default, highest', N'2/4')) AS t (N, Name, Expected)
LEFT JOIN @Snap AS s ON s.Test = t.N
ORDER BY t.N;

INSERT @Out SELECT N'rolled back', N'0', CAST(COUNT(*) AS NVARCHAR(10)), IIF(COUNT(*) = 0, N'PASS', N'FAIL')
FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-843%';

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
