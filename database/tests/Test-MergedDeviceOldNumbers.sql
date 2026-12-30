/*
    Tests for merged temperature/humidity devices and their old numbers                MBA-1019
    ---------------------------------------------------------------------------------------------
    Builds its own fixture inside a transaction and rolls everything back. Anything other than
    PASS is a failure. Needs an empty stg.stg_MeasurementDevicesCorrections (the SSIS package
    empties it after every run).

    Fixture, the shape database/data/Merge-SuffixedMeasurementDevices.sql leaves behind:
      ZZ-1019    active, quantity degC, two ranges: Temperature (old number ZZ-1019-1, calibrated)
                 and Humidity (old number ZZ-1019-2, no calibration date = "Not calibrated");
                 a one-axis degC certificate v1 (deviation 0.1) and a one-axis percent RH v2 (0.5)
      ZZ-1019-2  the retired humidity record
      ZZ-1019P-1 (PR #167 review) a meter's probe merged under its FIRST record, which keeps its
                 number: Temperature range with no old number, Humidity range with old number
                 ZZ-1019P-2 (retired); degC certificate v1 (0.2), percent RH v2 (0.6)

      1  dbo.fnDeviceForMabaId: the device's own number -> itself, no quantity
      2  an old number -> the merged device and the old record's quantity
      3  an unknown number -> nothing
      4  dbo.fnMeasurementDeviceRanges: two ranges, humidity "Not calibrated"
      5  station: GetMeasurementDevicesCorrections('ZZ-1019') -> the degC curve, though percent RH is newer
      6  station: GetMeasurementDevicesCorrections('ZZ-1019-2') -> the percent RH curve
      7  hourly sync: a percent RH certificate sent as ZZ-1019-2 lands on ZZ-1019 as percent RH, not on the retired record
      8  hourly sync: the merged device's quantity stays degC
      9  CreateEquipmentRecord refuses an old number with 51071
     10  EditEquipmentRecord refuses giving a device an old number with 51071
     11  station: an old number whose quantity has no certificate gets nothing, not the other curve
     12  station history (@GetLatestVersionOnly = 0) of a merged device: its own quantity only
     13  an active record created with an old number anyway does not capture it
     14  Save to DB with temperature points only: humidity range stays "Not calibrated"
     15  Save to DB with both quantities in one call: two certificates, both ranges dated
     16  a quantity the device has no range for is refused
     17  a filled range with one point is refused before any write (validation runs first; it does
         not prove the multi-range write's atomicity, which is the single transaction itself)
     18  Save to DB under an old number is refused with 51071
     19  Save to DB with each row's unit (UnitId) splits by quantity, as the report screen sends it
     20  a UnitId that maps to no quantity is refused (PR #84 review)
     21  each certificate of a merged device carries its own range's unit (PR #84 review)
     22  a save never moves a range's calibration date backwards (PR #84 review)
     23  with no next date from an order item, a range keeps its own interval (PR #84 review)
     24  with no next date and no interval, the device shows no expiry rather than the other
         range's past one (PR #84 review)
     25  a one-year interval carried across a leap day stays one year: 2027-03-01 -> 2028-03-01,
         not 2028-02-29 (PR #84 review)
     The probe that keeps its number (ZZ-1019P-1), cases 1, 2, 5, 6 and 7 again (PR #167 review):
     26  its own number -> itself, not "retired"
     27  its humidity record's old number -> the probe and percent RH
     28  station: GetMeasurementDevicesCorrections('ZZ-1019P-1') -> the degC curve
     29  station: GetMeasurementDevicesCorrections('ZZ-1019P-2') -> the percent RH curve
     30  hourly sync: a percent RH certificate sent as ZZ-1019P-2 lands on ZZ-1019P-1, not on the retired record
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(200), Result NVARCHAR(10));

DECLARE @DegC INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @Rh   INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);
DECLARE @UnitC  INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits WHERE ShortNameEn = NCHAR(176) + N'C' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);
DECLARE @UnitRH INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits WHERE ShortNameEn = N'%RH' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);

IF @DegC IS NULL OR @Rh IS NULL OR @UnitC IS NULL OR @UnitRH IS NULL
   OR EXISTS (SELECT 1 FROM stg.stg_MeasurementDevicesCorrections)
   OR EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-1019%')
BEGIN
    SELECT Seq = 0, Test = N'fixture', Expected = N'quantities, units, empty staging, no ZZ-1019', Actual = N'missing or busy', Result = N'SKIP';
    RETURN;
END;

DECLARE @Corr TABLE (ID INT, Value1 DECIMAL(18,6), Value2 DECIMAL(18,6), Deviation DECIMAL(18,6), Note NVARCHAR(500),
                     MeasurementDevicesId INT, MeasurementId INT, UnitID INT, CreatedDate DATETIME, CorVersion INT,
                     DepartmentId INT, Equation NVARCHAR(200));
DECLARE @Snap TABLE (Test INT, Actual NVARCHAR(200), Pass BIT);
DECLARE @Dev INT, @Old INT, @Other INT, @Set INT, @Err INT, @PDev INT, @POld INT;

BEGIN TRAN;

INSERT dbo.MeasurementDevices (MabaID, MeasurementId, WorkRangeMin, WorkRangeMax, WorkRangeUnitId, CalibrationDate,
                               NextCalibration, IsDeleted, DisplayToCoordinator, CreateDate)
VALUES (N'ZZ-1019', @DegC, -30, 60, @UnitC, '2026-03-01', '2027-03-31', 0, 1, SYSUTCDATETIME());
SET @Dev = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, MeasurementId, IsDeleted, DisplayToCoordinator, CreateDate, RemoveDate)
VALUES (N'ZZ-1019-2', @Rh, 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME());
SET @Old = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate)
VALUES (N'ZZ-1019-OTHER', 0, 1, SYSUTCDATETIME());
SET @Other = SCOPE_IDENTITY();

INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, RangeMin, RangeMax, UnitId,
                                    CalibrationDate, NextCalibration, LegacyMabaID, LegacyMeasurementDevicesId)
VALUES (@Dev, @DegC, -30, 60, @UnitC, '2026-03-01', '2027-03-31', N'ZZ-1019-1', @Dev),
       (@Dev, @Rh,    10, 90, @UnitRH, NULL, NULL, N'ZZ-1019-2', @Old);

INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem, CreatedDate)
VALUES (@Dev, @DegC, 1, 1, N'Manual', SYSUTCDATETIME());
SET @Set = SCOPE_IDENTITY();
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading) VALUES (@Set, 0, 0.1), (@Set, 50, 50.1);
INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem, CreatedDate)
VALUES (@Dev, @Rh, 1, 2, N'Manual', SYSUTCDATETIME());
SET @Set = SCOPE_IDENTITY();
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading) VALUES (@Set, 10, 10.5), (@Set, 90, 90.5);

/* the probe that keeps its number (PR #167 review) */
INSERT dbo.MeasurementDevices (MabaID, MeasurementId, WorkRangeMin, WorkRangeMax, WorkRangeUnitId, IsDeleted, DisplayToCoordinator, CreateDate)
VALUES (N'ZZ-1019P-1', @DegC, 0, 100, @UnitC, 0, 1, SYSUTCDATETIME());
SET @PDev = SCOPE_IDENTITY();
INSERT dbo.MeasurementDevices (MabaID, MeasurementId, IsDeleted, DisplayToCoordinator, CreateDate, RemoveDate)
VALUES (N'ZZ-1019P-2', @Rh, 1, 1, SYSUTCDATETIME(), SYSUTCDATETIME());
SET @POld = SCOPE_IDENTITY();
INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, RangeMin, RangeMax, UnitId, LegacyMabaID, LegacyMeasurementDevicesId)
VALUES (@PDev, @DegC, 0, 100, @UnitC, NULL, @PDev),
       (@PDev, @Rh,   0, 100, @UnitRH, N'ZZ-1019P-2', @POld);
INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem, CreatedDate)
VALUES (@PDev, @DegC, 1, 1, N'Manual', SYSUTCDATETIME());
SET @Set = SCOPE_IDENTITY();
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading) VALUES (@Set, 0, 0.2), (@Set, 50, 50.2);
INSERT dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem, CreatedDate)
VALUES (@PDev, @Rh, 1, 2, N'Manual', SYSUTCDATETIME());
SET @Set = SCOPE_IDENTITY();
INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading) VALUES (@Set, 10, 10.6), (@Set, 90, 90.6);

/* 26-27 */
INSERT @Snap SELECT 26, CONCAT(IIF(MeasurementDevicesId = @PDev, N'itself', N'other'), N', ', IIF(ViaLegacyMabaID = 1, N'retired', N'own number')),
       IIF(MeasurementDevicesId = @PDev AND MeasurementId IS NULL AND ViaLegacyMabaID = 0, 1, 0)
FROM dbo.fnDeviceForMabaId(N'ZZ-1019P-1');
INSERT @Snap SELECT 27, CONCAT(IIF(MeasurementDevicesId = @PDev, N'ZZ-1019P-1', N'other'), N', ', IIF(MeasurementId = @Rh, N'percent RH', N'other qty')),
       IIF(MeasurementDevicesId = @PDev AND MeasurementId = @Rh AND ViaLegacyMabaID = 1, 1, 0)
FROM dbo.fnDeviceForMabaId(N'ZZ-1019P-2');

/* 28-29 */
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019P-1', @GetLatestVersionOnly = 1;
INSERT @Snap SELECT 28, CONCAT(COUNT(*), N' rows, qty ', IIF(MIN(MeasurementId) = @DegC AND MAX(MeasurementId) = @DegC, N'degC', N'other'), N', dev ', MIN(Deviation)),
       IIF(COUNT(*) = 1 AND MIN(MeasurementId) = @DegC AND MIN(Deviation) = 0.2, 1, 0) FROM @Corr;
DELETE @Corr;
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019P-2', @GetLatestVersionOnly = 1;
INSERT @Snap SELECT 29, CONCAT(COUNT(*), N' rows, qty ', IIF(MIN(MeasurementId) = @Rh AND MAX(MeasurementId) = @Rh, N'percent RH', N'other'), N', dev ', MIN(Deviation)),
       IIF(COUNT(*) = 1 AND MIN(MeasurementId) = @Rh AND MIN(Deviation) = 0.6, 1, 0) FROM @Corr;
DELETE @Corr;

/* 1-3 */
INSERT @Snap SELECT 1, CONCAT(IIF(MeasurementDevicesId = @Dev, N'itself', N'other'), N', qty ', ISNULL(CAST(MeasurementId AS NVARCHAR(10)), N'none')),
       IIF(MeasurementDevicesId = @Dev AND MeasurementId IS NULL AND ViaLegacyMabaID = 0, 1, 0)
FROM dbo.fnDeviceForMabaId(N'ZZ-1019');
INSERT @Snap SELECT 2, CONCAT(IIF(MeasurementDevicesId = @Dev, N'ZZ-1019', N'other'), N', ', IIF(MeasurementId = @Rh, N'percent RH', N'other qty')),
       IIF(MeasurementDevicesId = @Dev AND MeasurementId = @Rh AND ViaLegacyMabaID = 1, 1, 0)
FROM dbo.fnDeviceForMabaId(N'ZZ-1019-2');
INSERT @Snap SELECT 3, CAST(COUNT(*) AS NVARCHAR(10)), IIF(COUNT(*) = 0, 1, 0) FROM dbo.fnDeviceForMabaId(N'ZZ-1019-9');

/* 4 */
INSERT @Snap SELECT 4, CONCAT(COUNT(*), N' ranges, ', SUM(IIF(MeasurementId = @Rh AND IsCalibrated = 0, 1, 0)), N' humidity not calibrated'),
       IIF(COUNT(*) = 2 AND SUM(IIF(MeasurementId = @Rh AND IsCalibrated = 0, 1, 0)) = 1
           AND SUM(IIF(MeasurementId = @DegC AND IsCalibrated = 1, 1, 0)) = 1, 1, 0)
FROM dbo.fnMeasurementDeviceRanges(@Dev);

/* 5-6 */
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019', @GetLatestVersionOnly = 1;
INSERT @Snap SELECT 5, CONCAT(COUNT(*), N' rows, qty ', IIF(MIN(MeasurementId) = @DegC AND MAX(MeasurementId) = @DegC, N'degC', N'other'), N', dev ', MIN(Deviation)),
       IIF(COUNT(*) = 1 AND MIN(MeasurementId) = @DegC AND MIN(Deviation) = 0.1, 1, 0) FROM @Corr;
DELETE @Corr;
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019-2', @GetLatestVersionOnly = 1;
INSERT @Snap SELECT 6, CONCAT(COUNT(*), N' rows, qty ', IIF(MIN(MeasurementId) = @Rh AND MAX(MeasurementId) = @Rh, N'percent RH', N'other'), N', dev ', MIN(Deviation)),
       IIF(COUNT(*) = 1 AND MIN(MeasurementId) = @Rh AND MIN(Deviation) = 0.5, 1, 0) FROM @Corr;

/* 12: the history of a merged device is its own quantity's only */
DELETE @Corr;
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019', @GetLatestVersionOnly = 0;
INSERT @Snap SELECT 12, CONCAT(COUNT(*), N' rows, ', SUM(IIF(MeasurementId = @Rh, 1, 0)), N' percent RH'),
       IIF(COUNT(*) = 1 AND SUM(IIF(MeasurementId = @Rh, 1, 0)) = 0, 1, 0) FROM @Corr;

/* 11: an old number whose quantity has no certificate gets nothing, never the other curve */
UPDATE dbo.DeviceCorrectionSets SET IsDeleted = 1 WHERE MeasurementDevicesId = @Dev AND MeasurementId = @Rh;
DELETE @Corr;
INSERT @Corr EXEC dbo.GetMeasurementDevicesCorrections @MabaID = N'ZZ-1019-2', @GetLatestVersionOnly = 1;
INSERT @Snap SELECT 11, CONCAT(COUNT(*), N' rows'), IIF(COUNT(*) = 0, 1, 0) FROM @Corr;
UPDATE dbo.DeviceCorrectionSets SET IsDeleted = 0 WHERE MeasurementDevicesId = @Dev AND MeasurementId = @Rh;

/* 7-8: a MABA 2000 percent RH certificate sent under the old number, and one under the device's own */
INSERT stg.stg_MeasurementDevicesCorrections
      (RangeStart, RangeStop, Value, DateAdded, CorVersion, MabaID, MeasurementNameEn, MeasurementNameHe,
       ShortNameEn, LongNameEn, ShortNameHe, LongNameHe, DepartmentHeb, MeasurementDevicesCorrectionsSourceId, Deviation)
SELECT 10, 90, N'x * (0)  + 0.7', SYSUTCDATETIME(), 77, v.Maba, m.NoteEn, m.NoteHe,
       m.NameEn, m.NoteEn, m.NameHe, m.NoteHe, N'טמפרטורה', v.Src, 0.7
FROM (VALUES (N'ZZ-1019-2', -1019001), (N'ZZ-1019', -1019002), (N'ZZ-1019P-2', -1019003)) AS v (Maba, Src)
JOIN dbo.Measurements AS m ON m.ID = @Rh;

EXEC stg.MergeMeasurementDevicesCorrection;

INSERT @Snap SELECT 30, CONCAT(SUM(IIF(s.MeasurementDevicesId = @PDev AND s.MeasurementId = @Rh, 1, 0)), N' on ZZ-1019P-1 as percent RH, ',
                               SUM(IIF(s.MeasurementDevicesId = @POld, 1, 0)), N' on the retired record'),
       IIF(SUM(IIF(s.MeasurementDevicesId = @PDev AND s.MeasurementId = @Rh, 1, 0)) = 1 AND SUM(IIF(s.MeasurementDevicesId = @POld, 1, 0)) = 0, 1, 0)
FROM dbo.DeviceCorrectionSets AS s
WHERE s.SourceSystem = N'MABA2000' AND s.SourceCorVersion = 77 AND s.MeasurementDevicesId IN (@PDev, @POld);

INSERT @Snap SELECT 7, CONCAT(SUM(IIF(s.MeasurementDevicesId = @Dev AND s.MeasurementId = @Rh, 1, 0)), N' on ZZ-1019 as percent RH, ',
                              SUM(IIF(s.MeasurementDevicesId = @Old, 1, 0)), N' on the retired record'),
       IIF(SUM(IIF(s.MeasurementDevicesId = @Dev AND s.MeasurementId = @Rh, 1, 0)) = 1 AND SUM(IIF(s.MeasurementDevicesId = @Old, 1, 0)) = 0, 1, 0)
FROM dbo.DeviceCorrectionSets AS s
WHERE s.SourceSystem = N'MABA2000' AND s.SourceCorVersion = 77 AND s.MeasurementDevicesId IN (@Dev, @Old);
INSERT @Snap SELECT 8, IIF(MeasurementId = @DegC, N'degC', N'changed'), IIF(MeasurementId = @DegC, 1, 0)
FROM dbo.MeasurementDevices WHERE ID = @Dev;

DELETE stg.stg_MeasurementDevicesCorrections;

/* 9-10 */
SET @Err = NULL;
BEGIN TRY
    EXEC dbo.CreateEquipmentRecord @MabaID = N'ZZ-1019-1';
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 9, ISNULL(CAST(@Err AS NVARCHAR(10)), N'created'), IIF(@Err = 51071, 1, 0);

SET @Err = NULL;
BEGIN TRY
    EXEC dbo.EditEquipmentRecord @ID = @Other, @MabaID = N'ZZ-1019-2';
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 10, ISNULL(CAST(@Err AS NVARCHAR(10)), N'saved'), IIF(@Err = 51071, 1, 0);

/* 14-18: "Save to DB" on a merged device (SaveMasterSensorCorrectionsBatch, points per quantity).
   The two that write come first, while the transaction is still writable; the refusals last. */
DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email IS NOT NULL ORDER BY ID);
DECLARE @Today DATE = dbo.fnIsraelToday();
DECLARE @Saved TABLE (Outcome NVARCHAR(10), CorVersion INT, Source NVARCHAR(20), MeasurementId INT,
                      Value1 DECIMAL(25,15), Value2 DECIMAL(25,15), Deviation DECIMAL(35,15), Equation NVARCHAR(300));
DECLARE @Pts NVARCHAR(MAX);

IF XACT_STATE() = 1
BEGIN
    /* 14: temperature only - the humidity range stays Not calibrated */
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = NULL, NextCalibration = NULL WHERE MeasurementDevicesId = @Dev;
    SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.2,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":40.3,"MeasurementId":', @DegC, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 14,
           CONCAT((SELECT COUNT(DISTINCT CorVersion) FROM @Saved WHERE Outcome = N'Saved'), N' saved; degC ',
                  IIF(SUM(IIF(r.MeasurementId = @DegC AND CAST(r.CalibrationDate AS DATE) = @Today, 1, 0)) = 1, N'dated', N'not dated'),
                  N'; RH ', IIF(SUM(IIF(r.MeasurementId = @Rh AND r.CalibrationDate IS NULL, 1, 0)) = 1, N'not calibrated', N'changed'),
                  N'; device ', IIF(MAX(CAST(md.CalibrationDate AS DATE)) = @Today, N'today', N'other')),
           IIF((SELECT COUNT(DISTINCT CorVersion) FROM @Saved WHERE Outcome = N'Saved') = 1
               AND SUM(IIF(r.MeasurementId = @DegC AND CAST(r.CalibrationDate AS DATE) = @Today, 1, 0)) = 1
               AND SUM(IIF(r.MeasurementId = @Rh AND r.CalibrationDate IS NULL, 1, 0)) = 1
               AND MAX(CAST(md.CalibrationDate AS DATE)) = @Today, 1, 0)
    FROM dbo.MeasurementDeviceRanges AS r JOIN dbo.MeasurementDevices AS md ON md.ID = r.MeasurementDevicesId
    WHERE r.MeasurementDevicesId = @Dev AND r.IsDeleted = 0;

    /* 15: both quantities in one call - two certificates, two versions, both ranges dated */
    DELETE @Saved;
    SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.25,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":40.35,"MeasurementId":', @DegC,
                      N'},{"Reference":20,"Reading":21,"MeasurementId":', @Rh, N'},{"Reference":80,"Reading":80.5,"MeasurementId":', @Rh, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 15,
           CONCAT((SELECT COUNT(DISTINCT MeasurementId) FROM @Saved WHERE Outcome = N'Saved'), N' quantities saved, ',
                  (SELECT COUNT(DISTINCT CorVersion) FROM @Saved), N' versions, ',
                  (SELECT COUNT(*) FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @Dev AND IsDeleted = 0 AND CalibrationDate IS NOT NULL), N' ranges dated'),
           IIF((SELECT COUNT(DISTINCT MeasurementId) FROM @Saved WHERE Outcome = N'Saved') = 2
               AND (SELECT COUNT(DISTINCT CorVersion) FROM @Saved) = 2
               AND (SELECT COUNT(*) FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @Dev AND IsDeleted = 0 AND CalibrationDate IS NOT NULL) = 2, 1, 0);

    /* 19: the screen sends each row's UNIT (what a calibration row carries); it maps to the quantity */
    DELETE @Saved;
    SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.4,"UnitId":', @UnitC, N'},{"Reference":40,"Reading":40.5,"UnitId":', @UnitC,
                      N'},{"Reference":20,"Reading":21.5,"UnitId":', @UnitRH, N'},{"Reference":80,"Reading":81,"UnitId":', @UnitRH, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 19,
           CONCAT(SUM(IIF(MeasurementId = @DegC, 1, 0)), N' degC segment, ', SUM(IIF(MeasurementId = @Rh, 1, 0)), N' percent RH segment'),
           IIF(SUM(IIF(MeasurementId = @DegC, 1, 0)) = 1 AND SUM(IIF(MeasurementId = @Rh, 1, 0)) = 1, 1, 0)
    FROM @Saved WHERE Outcome = N'Saved';

    /* 21: each certificate carries its own range's unit (PR #84 review) */
    INSERT @Snap SELECT 21,
           CONCAT(N'degC set unit ', IIF(MAX(IIF(s.MeasurementId = @DegC, s.UnitID, NULL)) = @UnitC, N'degC', N'other'),
                  N', RH set unit ', IIF(MAX(IIF(s.MeasurementId = @Rh, s.UnitID, NULL)) = @UnitRH, N'RH', N'other')),
           IIF(MAX(IIF(s.MeasurementId = @DegC, s.UnitID, NULL)) = @UnitC AND MAX(IIF(s.MeasurementId = @Rh, s.UnitID, NULL)) = @UnitRH, 1, 0)
    FROM dbo.DeviceCorrectionSets AS s
    WHERE s.MeasurementDevicesId = @Dev AND s.SourceSystem = N'Calibration' AND s.IsDeleted = 0;

    /* 22: a save never moves a range's calibration date backwards (PR #84 review) */
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = '2099-01-01' WHERE MeasurementDevicesId = @Dev AND MeasurementId = @Rh;
    DELETE @Saved;
    SET @Pts = CONCAT(N'[{"Reference":20,"Reading":22,"MeasurementId":', @Rh, N'},{"Reference":80,"Reading":82,"MeasurementId":', @Rh, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 22, CONVERT(NVARCHAR(10), CalibrationDate, 23), IIF(CAST(CalibrationDate AS DATE) = '2099-01-01', 1, 0)
    FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @Dev AND MeasurementId = @Rh AND IsDeleted = 0;

    /* 23: no next date from an order item -> the range keeps its own interval (PR #84 review, round 2) */
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = '2026-03-01', NextCalibration = '2027-03-01'
    WHERE MeasurementDevicesId = @Dev AND MeasurementId = @DegC;
    DELETE @Saved;
    SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.6,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":40.7,"MeasurementId":', @DegC, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 23, IIF(CAST(NextCalibration AS DATE) = DATEADD(YEAR, 1, @Today), N'today + 1 year', CONVERT(NVARCHAR(10), NextCalibration, 23)),
           IIF(CAST(CalibrationDate AS DATE) = @Today AND CAST(NextCalibration AS DATE) = DATEADD(YEAR, 1, @Today), 1, 0)
    FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @Dev AND MeasurementId = @DegC AND IsDeleted = 0;

    /* 24: no next date and no interval, the other range already expired -> the device shows no
       expiry, not the other range's past one (PR #84 review, round 2) */
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = NULL, NextCalibration = NULL
    WHERE MeasurementDevicesId = @Dev AND MeasurementId = @DegC;
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = '2024-06-01', NextCalibration = '2025-06-01'
    WHERE MeasurementDevicesId = @Dev AND MeasurementId = @Rh;
    DELETE @Saved;
    SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.8,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":40.9,"MeasurementId":', @DegC, N'}]');
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
    INSERT @Snap SELECT 24, CONCAT(N'device ', IIF(CAST(CalibrationDate AS DATE) = @Today, N'today', N'other'), N', next ',
                                   ISNULL(CONVERT(NVARCHAR(10), NextCalibration, 23), N'none')),
           IIF(CAST(CalibrationDate AS DATE) = @Today AND NextCalibration IS NULL, 1, 0)
    FROM dbo.MeasurementDevices WHERE ID = @Dev;

    /* 25: a one-year interval stays one year across a leap day (PR #84 review). The dates come from
       an order item: any existing one, re-dated to 2027-03-01 with no next date (rolled back) */
    DECLARE @Item INT = (SELECT TOP (1) OrderDetailsItemId FROM dbo.OrderDetailsItems ORDER BY OrderDetailsItemId DESC);
    IF @Item IS NOT NULL
    BEGIN
        UPDATE dbo.OrderDetailsItems SET ActualCalibrationDate = '2027-03-01', NextCalibrationDate = NULL WHERE OrderDetailsItemId = @Item;
        UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = '2026-03-01', NextCalibration = '2027-03-01'
        WHERE MeasurementDevicesId = @Dev AND MeasurementId = @DegC;
        DELETE @Saved;
        SET @Pts = CONCAT(N'[{"Reference":0,"Reading":1.0,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":41.1,"MeasurementId":', @DegC, N'}]');
        INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev,
                                                             @OrderDetailsItemId = @Item, @Data = @Pts, @Apply = 1;
        INSERT @Snap SELECT 25, CONCAT(CONVERT(NVARCHAR(10), CalibrationDate, 23), N' -> ', ISNULL(CONVERT(NVARCHAR(10), NextCalibration, 23), N'none')),
               IIF(CAST(CalibrationDate AS DATE) = '2027-03-01' AND CAST(NextCalibration AS DATE) = '2028-03-01', 1, 0)
        FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @Dev AND MeasurementId = @DegC AND IsDeleted = 0;
    END
END

/* 13: an active record created with an old number by some other writer does not capture it */
IF XACT_STATE() = 1
BEGIN
    INSERT dbo.MeasurementDevices (MabaID, IsDeleted, DisplayToCoordinator, CreateDate)
    VALUES (N'ZZ-1019-1', 0, 1, SYSUTCDATETIME());
    INSERT @Snap SELECT 13, IIF(MeasurementDevicesId = @Dev, N'ZZ-1019', N'the stray record'),
           IIF(MeasurementDevicesId = @Dev AND MeasurementId = @DegC, 1, 0)
    FROM dbo.fnDeviceForMabaId(N'ZZ-1019-1');
END

/* 16: a quantity the device has no range for is refused */
DECLARE @OtherQty INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE ID NOT IN (@DegC, @Rh) ORDER BY ID);
SET @Err = NULL;
SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.1,"MeasurementId":', @OtherQty, N'},{"Reference":5,"Reading":5.1,"MeasurementId":', @OtherQty, N'}]');
BEGIN TRY
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 0;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 16, ISNULL(CAST(@Err AS NVARCHAR(10)), N'accepted'), IIF(@Err = 51000, 1, 0);

/* 17: a filled range with one point is refused, and nothing of the call is saved */
DECLARE @SetsBefore INT = (SELECT COUNT(*) FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @Dev);
SET @Err = NULL;
SET @Pts = CONCAT(N'[{"Reference":0,"Reading":0.3,"MeasurementId":', @DegC, N'},{"Reference":40,"Reading":40.4,"MeasurementId":', @DegC,
                  N'},{"Reference":20,"Reading":21,"MeasurementId":', @Rh, N'}]');
BEGIN TRY
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev, @Data = @Pts, @Apply = 1;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 17, CONCAT(ISNULL(CAST(@Err AS NVARCHAR(10)), N'accepted'), N', ',
                               (SELECT COUNT(*) FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @Dev) - @SetsBefore, N' new sets'),
       IIF(@Err = 51000 AND (SELECT COUNT(*) FROM dbo.DeviceCorrectionSets WHERE MeasurementDevicesId = @Dev) = @SetsBefore, 1, 0);

/* 18: an old number as @MabaID is refused with 51071 */
SET @Err = NULL;
BEGIN TRY
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MabaID = N'ZZ-1019-2',
                                                         @Data = N'[{"Reference":20,"Reading":21},{"Reference":80,"Reading":80.5}]', @Apply = 0;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 18, ISNULL(CAST(@Err AS NVARCHAR(10)), N'accepted'), IIF(@Err = 51071, 1, 0);

/* 20: a UnitId that maps to no quantity is refused, not saved as the device's own quantity */
SET @Err = NULL;
BEGIN TRY
    INSERT @Saved EXEC dbo.SaveMasterSensorCorrectionsBatch @LoggedInUserEmail = @Email, @MeasurementDevicesId = @Dev,
         @Data = N'[{"Reference":20,"Reading":21,"UnitId":-77},{"Reference":80,"Reading":80.5,"UnitId":-77}]', @Apply = 0;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Snap SELECT 20, ISNULL(CAST(@Err AS NVARCHAR(10)), N'accepted'), IIF(@Err = 51000, 1, 0);

IF @@TRANCOUNT > 0 ROLLBACK;

INSERT @Out (Test, Expected, Actual, Result)
SELECT t.Name, t.Expected, ISNULL(s.Actual, N'no row'), IIF(s.Pass = 1, N'PASS', N'FAIL')
FROM (VALUES (1, N'1 own number -> itself', N'itself, qty none'),
             (2, N'2 old number -> merged device + quantity', N'ZZ-1019, percent RH'),
             (3, N'3 unknown number -> nothing', N'0'),
             (4, N'4 two ranges, humidity Not calibrated', N'2 ranges, 1 humidity not calibrated'),
             (5, N'5 station, device number -> degC curve', N'1 rows, qty degC, dev 0.1'),
             (6, N'6 station, old number -> percent RH curve', N'1 rows, qty percent RH, dev 0.5'),
             (7, N'7 sync: old number lands on merged device', N'1 on ZZ-1019 as percent RH, 0 on retired'),
             (8, N'8 sync: merged device quantity unchanged', N'degC'),
             (9, N'9 create with an old number -> 51071', N'51071'),
             (10, N'10 edit to an old number -> 51071', N'51071'),
             (11, N'11 old number, no certificate of its quantity -> nothing', N'0 rows'),
             (12, N'12 history of a merged device -> its quantity only', N'1 rows, 0 percent RH'),
             (13, N'13 stray active record with an old number -> merged device', N'ZZ-1019'),
             (14, N'14 save temperature only: humidity stays Not calibrated', N'1 saved; degC dated; RH not calibrated; device today'),
             (15, N'15 save both quantities in one call', N'2 quantities saved, 2 versions, 2 ranges dated'),
             (16, N'16 save a quantity the device has no range for -> refused', N'51000'),
             (17, N'17 one point in a filled range -> refused before any write', N'51000, 0 new sets'),
             (18, N'18 save under an old number -> 51071', N'51071'),
             (19, N'19 save with row units -> split by quantity', N'1 degC segment, 1 percent RH segment'),
             (20, N'20 a UnitId that maps to no quantity -> refused', N'51000'),
             (21, N'21 each certificate carries its range''s unit', N'degC set unit degC, RH set unit RH'),
             (22, N'22 a save never moves a range date backwards', N'2099-01-01'),
             (23, N'23 no next date from the item -> range keeps its interval', N'today + 1 year'),
             (24, N'24 no next date, other range expired -> device shows none', N'device today, next none'),
             (25, N'25 one-year interval across a leap day stays one year', N'2027-03-01 -> 2028-03-01'),
             (26, N'26 probe that keeps its number -> itself, not retired', N'itself, own number'),
             (27, N'27 its humidity record''s old number -> the probe + percent RH', N'ZZ-1019P-1, percent RH'),
             (28, N'28 station, probe number -> degC curve', N'1 rows, qty degC, dev 0.2'),
             (29, N'29 station, humidity old number -> percent RH curve', N'1 rows, qty percent RH, dev 0.6'),
             (30, N'30 sync: old number lands on the probe', N'1 on ZZ-1019P-1 as percent RH, 0 on retired')) AS t (N, Name, Expected)
LEFT JOIN @Snap AS s ON s.Test = t.N
ORDER BY t.N;

INSERT @Out SELECT N'rolled back', N'0', CAST(COUNT(*) AS NVARCHAR(10)), IIF(COUNT(*) = 0, N'PASS', N'FAIL')
FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-1019%';

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
