/*
    Tests for the master picker's certificate status                                            MBA-939
        dbo.GetAllCalibrationDevices, column CertificateStatus
    ---------------------------------------------------------------------------------------------
    Anything other than PASS is a failure; SKIP means the database holds no row that fits.
    Every case runs in its own transaction and is rolled back. Fixtures are picked from the data,
    never hard-coded (identities differ between STAGE and PROD).

        @S   a live sensor with no certificate and no dated range
        @C   a live sensor with a certificate and no dated range
        @R   a live device with a range; case 5 removes its certificates and dates one range

      1  @S with no serial and no calibration date          -> Unidentified
      2  @S with a serial number only                        -> NoCertificate
      3  @S with a calibration date only                     -> NoCertificate
      4  @S with a blank (spaces) serial number              -> Unidentified
      5  @R with no serial and no date on the device itself  -> NoCertificate (the range's date)
      6  @C with no serial and no calibration date           -> Certificate
      7  @C with its certificates deleted                    -> Unidentified
      8  NO_SENSOR                                           -> NULL
      9  the full list: no NULL status except NO_SENSOR, and only the three known values
     10  the longest statement (loggers + the connection filter) still runs. The column took the
         dynamic SQL past 4,000 characters, and CONCAT without a MAX argument truncated it.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(40));

DROP TABLE IF EXISTS #D;
CREATE TABLE #D (ID SQL_VARIANT, MabaID SQL_VARIANT, Model SQL_VARIANT, SerialNumber SQL_VARIANT, LastCalibrationDate SQL_VARIANT,
                 NextCalibration SQL_VARIANT, Status SQL_VARIANT, NameHebrew SQL_VARIANT, NameEnglish SQL_VARIANT,
                 UnitId SQL_VARIANT, UnitName SQL_VARIANT, WorkRangeUnitId SQL_VARIANT, WorkRangeUnitName SQL_VARIANT,
                 LowerDomainBorder SQL_VARIANT, UpperDomainBorder SQL_VARIANT, LowerDomainBorder2 SQL_VARIANT,
                 UpperDomainBorder2 SQL_VARIANT, WorkRangeUnitName2 SQL_VARIANT, MeasurmentName SQL_VARIANT,
                 DepartmentName SQL_VARIANT, IP SQL_VARIANT, Resolution SQL_VARIANT, DefaultDecimalPlaces SQL_VARIANT,
                 HighestDecimalPlaces SQL_VARIANT, ChannelsNumber SQL_VARIANT, ConnectionPoints SQL_VARIANT,
                 Connection SQL_VARIANT, MeasurementId SQL_VARIANT, MainClassId SQL_VARIANT, SubClassId SQL_VARIANT,
                 MeasurementDeviceUnitGroupId SQL_VARIANT, RangesJson NVARCHAR(MAX), CertificateStatus NVARCHAR(20));

DECLARE @S INT, @C INT, @R INT, @NoSensor INT, @Status NVARCHAR(20);

SELECT TOP (1) @S = md.ID
FROM dbo.MeasurementDevices AS md
WHERE md.MainClassId = 2 AND md.IsDeleted = 0 AND md.RemoveDate IS NULL AND md.MabaID <> N'NO_SENSOR'
  AND NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS s WHERE s.MeasurementDevicesId = md.ID AND s.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                  WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0 AND r.CalibrationDate IS NOT NULL)
ORDER BY md.ID;

SELECT TOP (1) @C = md.ID
FROM dbo.MeasurementDevices AS md
WHERE md.MainClassId = 2 AND md.IsDeleted = 0 AND md.RemoveDate IS NULL AND md.MabaID <> N'NO_SENSOR'
  AND EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS s
              JOIN dbo.DeviceCorrectionPoints AS p ON p.DeviceCorrectionSetId = s.DeviceCorrectionSetId
              WHERE s.MeasurementDevicesId = md.ID AND s.IsDeleted = 0)
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                  WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0 AND r.CalibrationDate IS NOT NULL)
ORDER BY md.ID;

/* Any device with a live range; case 5 deletes its certificates and dates that range itself. */
SELECT TOP (1) @R = md.ID
FROM dbo.MeasurementDevices AS md
JOIN dbo.MeasurementDevicesMainClasses AS mc ON mc.Id = md.MainClassId
WHERE md.IsDeleted = 0 AND md.RemoveDate IS NULL AND md.MabaID <> N'NO_SENSOR'
  AND EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0)
ORDER BY md.ID;

SELECT @NoSensor = MIN(ID) FROM dbo.MeasurementDevices WHERE MabaID = N'NO_SENSOR' AND IsDeleted = 0 AND RemoveDate IS NULL;

/* 1-4: @S */
IF @S IS NULL
    INSERT @Out SELECT N'1-4 fixture @S', N'a sensor with no certificate', N'none', N'SKIP';
ELSE
BEGIN
    BEGIN TRAN;
    UPDATE dbo.MeasurementDevices SET SerialNumber = NULL, CalibrationDate = NULL WHERE ID = @S;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @S;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'1 no serial, no date, no certificate', N'Unidentified', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'Unidentified', N'PASS', N'FAIL');

    UPDATE dbo.MeasurementDevices SET SerialNumber = N'T-MBA939' WHERE ID = @S;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @S;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'2 serial number only', N'NoCertificate', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'NoCertificate', N'PASS', N'FAIL');

    UPDATE dbo.MeasurementDevices SET SerialNumber = NULL, CalibrationDate = '2026-01-01' WHERE ID = @S;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @S;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'3 calibration date only', N'NoCertificate', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'NoCertificate', N'PASS', N'FAIL');

    UPDATE dbo.MeasurementDevices SET SerialNumber = N'   ', CalibrationDate = NULL WHERE ID = @S;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @S;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'4 blank serial number', N'Unidentified', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'Unidentified', N'PASS', N'FAIL');
    ROLLBACK;
END;

/* 5: @R */
IF @R IS NULL
    INSERT @Out SELECT N'5 fixture @R', N'a device with a dated range', N'none', N'SKIP';
ELSE
BEGIN
    BEGIN TRAN;
    UPDATE dbo.MeasurementDevices SET SerialNumber = NULL, CalibrationDate = NULL WHERE ID = @R;
    UPDATE dbo.DeviceCorrectionSets SET IsDeleted = 1 WHERE MeasurementDevicesId = @R;
    UPDATE dbo.MeasurementDeviceRanges SET CalibrationDate = NULL WHERE MeasurementDevicesId = @R;
    UPDATE TOP (1) dbo.MeasurementDeviceRanges SET CalibrationDate = '2026-01-01'
    WHERE MeasurementDevicesId = @R AND IsDeleted = 0;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @R;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'5 only a range carries a calibration date', N'NoCertificate', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'NoCertificate', N'PASS', N'FAIL');
    ROLLBACK;
END;

/* 6-7: @C */
IF @C IS NULL
    INSERT @Out SELECT N'6-7 fixture @C', N'a sensor with a certificate', N'none', N'SKIP';
ELSE
BEGIN
    BEGIN TRAN;
    UPDATE dbo.MeasurementDevices SET SerialNumber = NULL, CalibrationDate = NULL WHERE ID = @C;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @C;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'6 certificate, no serial, no date', N'Certificate', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'Certificate', N'PASS', N'FAIL');

    UPDATE dbo.DeviceCorrectionSets SET IsDeleted = 1 WHERE MeasurementDevicesId = @C;
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @C;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'7 certificates deleted, no serial, no date', N'Unidentified', ISNULL(@Status, N'(null)'),
           IIF(@Status = N'Unidentified', N'PASS', N'FAIL');
    ROLLBACK;
END;

/* 8: NO_SENSOR (exists on STAGE only) */
IF @NoSensor IS NULL
    INSERT @Out SELECT N'8 NO_SENSOR', N'NULL', N'no NO_SENSOR row', N'SKIP';
ELSE
BEGIN
    SET @Status = N'(no row)'; DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @CalibrationDeviceId = @NoSensor;
    SELECT @Status = CertificateStatus FROM #D;
    INSERT @Out SELECT N'8 NO_SENSOR placeholder', N'NULL', ISNULL(@Status, N'(null)'),
           IIF(@Status IS NULL, N'PASS', N'FAIL');
END;

/* 9: the full list */
DECLARE @Bad INT, @Total INT;
DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @ConnectableLoggersOnly = 0;
SELECT @Total = COUNT(*),
       @Bad = SUM(CASE WHEN CertificateStatus IS NULL AND CAST(MabaID AS NVARCHAR(100)) <> N'NO_SENSOR' THEN 1
                       WHEN CertificateStatus IS NOT NULL
                        AND CertificateStatus NOT IN (N'Certificate', N'NoCertificate', N'Unidentified') THEN 1
                       ELSE 0 END)
FROM #D;
INSERT @Out SELECT N'9 full list: only the known values', N'0 bad rows', CONCAT(@Bad, N' bad of ', @Total),
       IIF(@Bad = 0 AND @Total > 0, N'PASS', N'FAIL');

/* 10: the longest statement */
DECLARE @Err NVARCHAR(400) = NULL;
DELETE #D;
BEGIN TRY
    INSERT #D EXEC dbo.GetAllCalibrationDevices @MeasurementDevicesMainClassId = 7, @ConnectableLoggersOnly = 1;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
END CATCH;
SELECT @Total = COUNT(*) FROM #D;
INSERT @Out SELECT N'10 loggers + connection filter runs', N'no error', COALESCE(LEFT(@Err, 60), CONCAT(@Total, N' rows')),
       IIF(@Err IS NULL, N'PASS', N'FAIL');

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
