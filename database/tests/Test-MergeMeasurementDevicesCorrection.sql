/*
    Tests for stg.MergeMeasurementDevicesCorrection - the generic-table half             MBA-950
    ---------------------------------------------------------------------------------------------
    Writes staging rows, runs the merge, reads the result, rolls everything back. Anything other
    than PASS is a failure. Needs an empty stg.stg_MeasurementDevicesCorrections (the SSIS package
    empties it after every run) and master 31-77 with a live temperature certificate.

    A MABA 2000 certificate of two ranges, by hand:
        [0, 50]    x * (0.002)  + 0.1     deviation 0.1 at 0, 0.2 at 50
        [50, 100]  x * (-0.001) + 0.25    deviation 0.2 at 50, 0.15 at 100
    so three points (0, 0.1) (50, 0.2) (100, 0.15), and at a reading of 25 the deviation is 0.15.

      1  one new certificate, MABA2000, SourceCorVersion = the staging version, three points
      2  it is the current one: dbo.fnMasterValueAfterCorrection answers 0.15 at 25
      3  its CorVersion is MABA 2000's own number when that is above the device's highest
      4  the old table gets the two range rows too (kept as an archive)
      5  a second run with the same staging rows writes nothing
      6  the second range arriving in a later run is appended to the same certificate
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(10));

DECLARE @Maba NVARCHAR(50) = N'31-77';
DECLARE @D INT = (SELECT TOP (1) ID FROM dbo.MeasurementDevices WHERE MabaID = @Maba ORDER BY IsDeleted, ID);
DECLARE @DegC INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @Top INT = (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @D AND IsDeleted = 0);
DECLARE @SrcVer INT = ISNULL(@Top, 0) + 100;
DECLARE @Src1 INT = -950001, @Src2 INT = -950002;

IF @D IS NULL OR @DegC IS NULL OR EXISTS (SELECT 1 FROM stg.stg_MeasurementDevicesCorrections)
BEGIN
    SELECT Seq = 0, Test = N'fixture', Expected = N'31-77, degC, empty staging', Actual = N'missing or staging busy', Result = N'SKIP';
    RETURN;
END;

DECLARE @Snap TABLE (Step INT, Sets INT, Points INT, SrcVer INT, Ver INT, Dev025 DECIMAL(18,6), OldRows INT);

BEGIN TRAN;

/* 1-4: the first range only, as if the certificate arrived in two runs */
INSERT stg.stg_MeasurementDevicesCorrections
      (RangeStart, RangeStop, Value, DateAdded, CorVersion, MabaID, MeasurementNameEn, MeasurementNameHe,
       ShortNameEn, LongNameEn, ShortNameHe, LongNameHe, DepartmentHeb, MeasurementDevicesCorrectionsSourceId, Deviation)
SELECT 0, 50, N'x * (0.002)  + 0.1', GETDATE(), @SrcVer, @Maba, m.NoteEn, m.NoteHe,
       m.NameEn, m.NoteEn, m.NameHe, m.NoteHe, N'טמפרטורה', @Src1, 0.1
FROM dbo.Measurements AS m WHERE m.ID = @DegC;

EXEC stg.MergeMeasurementDevicesCorrection;
DELETE stg.stg_MeasurementDevicesCorrections;

/* 6: the second range in a later run */
INSERT stg.stg_MeasurementDevicesCorrections
      (RangeStart, RangeStop, Value, DateAdded, CorVersion, MabaID, MeasurementNameEn, MeasurementNameHe,
       ShortNameEn, LongNameEn, ShortNameHe, LongNameHe, DepartmentHeb, MeasurementDevicesCorrectionsSourceId, Deviation)
SELECT 50, 100, N'x * (-0.001)  + 0.25', GETDATE(), @SrcVer, @Maba, m.NoteEn, m.NoteHe,
       m.NameEn, m.NoteEn, m.NameHe, m.NoteHe, N'טמפרטורה', @Src2, 0.2
FROM dbo.Measurements AS m WHERE m.ID = @DegC;
/* and the first again, as a full resend would bring it */
INSERT stg.stg_MeasurementDevicesCorrections
      (RangeStart, RangeStop, Value, DateAdded, CorVersion, MabaID, MeasurementNameEn, MeasurementNameHe,
       ShortNameEn, LongNameEn, ShortNameHe, LongNameHe, DepartmentHeb, MeasurementDevicesCorrectionsSourceId, Deviation)
SELECT 0, 50, N'x * (0.002)  + 0.1', GETDATE(), @SrcVer, @Maba, m.NoteEn, m.NoteHe,
       m.NameEn, m.NoteEn, m.NameHe, m.NoteHe, N'טמפרטורה', @Src1, 0.1
FROM dbo.Measurements AS m WHERE m.ID = @DegC;

EXEC stg.MergeMeasurementDevicesCorrection;

INSERT @Snap
SELECT 1, COUNT(DISTINCT s.DeviceCorrectionSetId), COUNT(p.DeviceCorrectionPointId), MAX(s.SourceCorVersion), MAX(s.CorVersion),
       (SELECT Deviation FROM dbo.fnMasterValueAfterCorrection(@D, 25, @DegC)),
       (SELECT COUNT(*) FROM dbo.MeasurementDevicesCorrections WHERE MeasurementDevicesCorrectionsSourceId IN (@Src1, @Src2))
FROM dbo.DeviceCorrectionSets AS s
LEFT JOIN dbo.DeviceCorrectionPoints AS p ON p.DeviceCorrectionSetId = s.DeviceCorrectionSetId
WHERE s.MeasurementDevicesId = @D AND s.SourceSystem = N'MABA2000' AND s.SourceCorVersion = @SrcVer;

INSERT @Out SELECT N'6 both ranges are marked as copied', N'2', CAST(COUNT(*) AS NVARCHAR(10)),
       IIF(COUNT(*) = 2, N'PASS', N'FAIL')
FROM dbo.DeviceCorrectionPoints WHERE SourceRowId IN (@Src1, @Src2);

/* 5: the same staging rows again */
EXEC stg.MergeMeasurementDevicesCorrection;
INSERT @Snap (Step, Sets, Points)
SELECT 5, COUNT(DISTINCT s.DeviceCorrectionSetId), COUNT(p.DeviceCorrectionPointId)
FROM dbo.DeviceCorrectionSets AS s
LEFT JOIN dbo.DeviceCorrectionPoints AS p ON p.DeviceCorrectionSetId = s.DeviceCorrectionSetId
WHERE s.MeasurementDevicesId = @D AND s.SourceSystem = N'MABA2000' AND s.SourceCorVersion = @SrcVer;

ROLLBACK;

INSERT @Out SELECT N'1 one certificate, three points (0, 50, 100)', N'1 set, 3 points', CONCAT(Sets, N' set, ', Points, N' points'),
       IIF(Sets = 1 AND Points = 3, N'PASS', N'FAIL') FROM @Snap WHERE Step = 1;
INSERT @Out SELECT N'2 it is current: deviation at 25', N'0.150000', CAST(Dev025 AS NVARCHAR(60)),
       IIF(Dev025 = 0.15, N'PASS', N'FAIL') FROM @Snap WHERE Step = 1;
INSERT @Out SELECT N'3 CorVersion = MABA 2000 version (above the device top)', CAST(@SrcVer AS NVARCHAR(20)), CONCAT(Ver, N' / source ', SrcVer),
       IIF(Ver = @SrcVer AND SrcVer = @SrcVer, N'PASS', N'FAIL') FROM @Snap WHERE Step = 1;
INSERT @Out SELECT N'4 the old table archives both ranges', N'2', CAST(OldRows AS NVARCHAR(10)),
       IIF(OldRows = 2, N'PASS', N'FAIL') FROM @Snap WHERE Step = 1;
INSERT @Out SELECT N'5 a second run writes nothing', N'1 set, 3 points', CONCAT(Sets, N' set, ', Points, N' points'),
       IIF(Sets = 1 AND Points = 3, N'PASS', N'FAIL') FROM @Snap WHERE Step = 5;
INSERT @Out SELECT N'rolled back', N'0', CAST(COUNT(*) AS NVARCHAR(10)), IIF(COUNT(*) = 0, N'PASS', N'FAIL')
FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @D AND SourceCorVersion = @SrcVer;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
