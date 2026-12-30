/*
    Tests for the sensor list holding the merged temperature/humidity loggers                   MBA-1019
        dbo.GetAllCalibrationDevices @MeasurementDevicesMainClassId = 2   (the app's getSensorsList)
    ---------------------------------------------------------------------------------------------
    Jira 39193: after the merge, 30-1161 ... 30-1169 are data loggers (class 7) with a degC and a
    percent RH range, so page 2 (chamber positions), the Pointer import and the manual sensor pick,
    which all read the sensor list, could no longer find them. The sensor list now also returns a
    class 7 device that has a live range; nothing else changes.

    Builds its own fixture inside one transaction and rolls everything back. Anything other than
    PASS is a failure.

        ZZ-1019S   a sensor (class 2)
        ZZ-1019M   a merged logger: class 7, a live range, no connection value
        ZZ-1019L   a plain logger: class 7, no range, no connection value
        ZZ-1019C   a connectable logger: class 7, no range, Connection = USB
        ZZ-1019X   a logger whose only range is deleted

      1  sensor list has the sensor
      2  sensor list has the merged logger, with its ranges
      3  sensor list does not have a plain logger
      4  sensor list does not have a connectable logger without ranges
      5  sensor list does not have a logger whose only range is deleted
      6  logger list (connectable only) unchanged: has ZZ-1019C, not the merged logger
      7  logger list unfiltered unchanged: has the merged and the plain logger, not the sensor
      8  every row of the sensor list is a sensor or a data logger with a live range
     PR #161 review - the same rule where a sensor is saved and read back:
      9  the full list (no class) has the merged logger, not the plain one
     10  AssignMeasurmentDevicesToCalibrator saves the merged logger as a sensor on ZZ-1019C
     11  GetSensorsConfiguredByCalibrator returns it as a configured sensor of ZZ-1019C
     12  AssignMeasurmentDevicesToCalibrator still refuses a plain logger as the sensor (51000)
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(100), Result NVARCHAR(10));

DECLARE @DegC  INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
DECLARE @UnitC INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                      WHERE ShortNameEn = NCHAR(176) + N'C' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);

IF @DegC IS NULL OR @UnitC IS NULL OR EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-1019%')
BEGIN
    SELECT Seq = 0, Test = N'fixture', Expected = N'degC quantity and unit, no ZZ-1019 rows', Actual = N'missing or busy', Result = N'SKIP';
    RETURN;
END;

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

DECLARE @Has TABLE (List CHAR(1), MabaID NVARCHAR(50), HasRanges BIT);
DECLARE @Bad INT, @Total INT;

BEGIN TRAN;

INSERT dbo.MeasurementDevices (MabaID, MainClassId, Connection, IsDeleted, DisplayToCoordinator, CreateDate)
VALUES (N'ZZ-1019S', 2, NULL,   0, 1, SYSUTCDATETIME()),
       (N'ZZ-1019M', 7, NULL,   0, 1, SYSUTCDATETIME()),
       (N'ZZ-1019L', 7, NULL,   0, 1, SYSUTCDATETIME()),
       (N'ZZ-1019C', 7, N'USB', 0, 1, SYSUTCDATETIME()),
       (N'ZZ-1019X', 7, NULL,   0, 1, SYSUTCDATETIME());

INSERT dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId, RangeMin, RangeMax, UnitId, IsDeleted)
SELECT md.ID, @DegC, -30, 60, @UnitC, IIF(md.MabaID = N'ZZ-1019X', 1, 0)
FROM dbo.MeasurementDevices AS md WHERE md.MabaID IN (N'ZZ-1019M', N'ZZ-1019X');

/* S = sensor list, L = logger list (connectable only, the default), U = logger list unfiltered */
DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @MeasurementDevicesMainClassId = 2;
INSERT @Has SELECT 'S', CAST(MabaID AS NVARCHAR(50)), IIF(RangesJson IS NULL, 0, 1) FROM #D WHERE CAST(MabaID AS NVARCHAR(50)) LIKE N'ZZ-1019%';

SELECT @Total = COUNT(*),
       @Bad = SUM(CASE WHEN md.MainClassId = 2 THEN 0
                       WHEN md.MainClassId = 7 AND hr.HasRange = 1 THEN 0
                       ELSE 1 END)
FROM #D JOIN dbo.MeasurementDevices AS md ON md.ID = CAST(#D.ID AS INT)
/* a subquery is not allowed inside SUM, so the range check is applied first */
OUTER APPLY (SELECT TOP (1) HasRange = 1 FROM dbo.MeasurementDeviceRanges AS r
             WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0) AS hr;

DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @MeasurementDevicesMainClassId = 7;
INSERT @Has SELECT 'L', CAST(MabaID AS NVARCHAR(50)), IIF(RangesJson IS NULL, 0, 1) FROM #D WHERE CAST(MabaID AS NVARCHAR(50)) LIKE N'ZZ-1019%';

DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices @MeasurementDevicesMainClassId = 7, @ConnectableLoggersOnly = 0;
INSERT @Has SELECT 'U', CAST(MabaID AS NVARCHAR(50)), IIF(RangesJson IS NULL, 0, 1) FROM #D WHERE CAST(MabaID AS NVARCHAR(50)) LIKE N'ZZ-1019%';

/* A = the full list, no class (connectable loggers only, the default) */
DELETE #D; INSERT #D EXEC dbo.GetAllCalibrationDevices;
INSERT @Has SELECT 'A', CAST(MabaID AS NVARCHAR(50)), IIF(RangesJson IS NULL, 0, 1) FROM #D WHERE CAST(MabaID AS NVARCHAR(50)) LIKE N'ZZ-1019%';

/* 10-12: save the merged logger as a sensor of ZZ-1019C, read it back, then a refusal (last, so
   the transaction is still writable for the save) */
/* the same user pick as Test-SensorDecimalPlaces: active, an e-mail that resolves to this user only,
   and short enough for the procedures' parameters (PR #161 review) */
DECLARE @Email NVARCHAR(100) = (SELECT TOP (1) u.Email FROM dbo.Users AS u
                                WHERE u.IsActive = 1 AND u.Email LIKE N'%_@_%' AND LEN(u.Email) <= 50
                                  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
                                ORDER BY u.ID);
DECLARE @LoggerC INT = (SELECT ID FROM dbo.MeasurementDevices WHERE MabaID = N'ZZ-1019C');
DECLARE @MergedM INT = (SELECT ID FROM dbo.MeasurementDevices WHERE MabaID = N'ZZ-1019M');
DECLARE @PlainL  INT = (SELECT ID FROM dbo.MeasurementDevices WHERE MabaID = N'ZZ-1019L');
DECLARE @SaveErr NVARCHAR(400) = NULL, @RefuseErr INT = NULL, @Configured INT = NULL;

BEGIN TRY
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @Email, @LoggerMeasurementDeviceId = @LoggerC,
         @FlowRate = N'1', @Interval = 1, @CommunicationProtocol = N'USB', @CommunicationDetails = N'',
         @SensorMeasurementDeviceId = @MergedM, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'1,2';
END TRY
BEGIN CATCH
    SET @SaveErr = CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE());
END CATCH;

/* the configured-sensor result set, shaped from the procedure's own description */
IF XACT_STATE() = 1
BEGIN
    DROP TABLE IF EXISTS #C;
    CREATE TABLE #C (zz_dummy INT NULL);
    DECLARE @Cols NVARCHAR(MAX) = (SELECT STRING_AGG(CAST(QUOTENAME(name) + N' ' + system_type_name + N' NULL' AS NVARCHAR(MAX)), N', ')
                                                WITHIN GROUP (ORDER BY column_ordinal)
                                   FROM sys.dm_exec_describe_first_result_set_for_object(OBJECT_ID(N'dbo.GetSensorsConfiguredByCalibrator'), 0));
    EXEC (N'ALTER TABLE #C ADD ' + @Cols + N'; ALTER TABLE #C DROP COLUMN zz_dummy;');
    INSERT #C EXEC dbo.GetSensorsConfiguredByCalibrator @LoggedInUserEmail = @Email, @LoggerMeasurementDeviceId = @LoggerC;
    EXEC sp_executesql N'SELECT @n = COUNT(*) FROM #C WHERE SensorMeasurementDeviceId = @id', N'@n INT OUTPUT, @id INT', @n = @Configured OUTPUT, @id = @MergedM;
END;

BEGIN TRY
    EXEC dbo.AssignMeasurmentDevicesToCalibrator @LoggedInUserEmail = @Email, @LoggerMeasurementDeviceId = @LoggerC,
         @FlowRate = N'1', @Interval = 1, @CommunicationProtocol = N'USB', @CommunicationDetails = N'',
         @SensorMeasurementDeviceId = @PlainL, @UnitId = NULL, @WorkRangeUnitId = NULL, @ChannelNumbers = N'3';
END TRY
BEGIN CATCH
    SET @RefuseErr = ERROR_NUMBER();
END CATCH;

IF @@TRANCOUNT > 0 ROLLBACK;

DECLARE @S NVARCHAR(100) = ISNULL((SELECT STRING_AGG(MabaID, N',') WITHIN GROUP (ORDER BY MabaID) FROM @Has WHERE List = 'S'), N'none');
DECLARE @L NVARCHAR(100) = ISNULL((SELECT STRING_AGG(MabaID, N',') WITHIN GROUP (ORDER BY MabaID) FROM @Has WHERE List = 'L'), N'none');
DECLARE @U NVARCHAR(100) = ISNULL((SELECT STRING_AGG(MabaID, N',') WITHIN GROUP (ORDER BY MabaID) FROM @Has WHERE List = 'U'), N'none');

INSERT @Out SELECT N'1 sensor list has the sensor', N'ZZ-1019S', @S,
       IIF(EXISTS (SELECT 1 FROM @Has WHERE List = 'S' AND MabaID = N'ZZ-1019S'), N'PASS', N'FAIL');
INSERT @Out SELECT N'2 sensor list has the merged logger, with its ranges', N'ZZ-1019M with ranges', @S,
       IIF(EXISTS (SELECT 1 FROM @Has WHERE List = 'S' AND MabaID = N'ZZ-1019M' AND HasRanges = 1), N'PASS', N'FAIL');
INSERT @Out SELECT N'3 sensor list: no plain logger', N'no ZZ-1019L', @S,
       IIF(NOT EXISTS (SELECT 1 FROM @Has WHERE List = 'S' AND MabaID = N'ZZ-1019L'), N'PASS', N'FAIL');
INSERT @Out SELECT N'4 sensor list: no connectable logger without ranges', N'no ZZ-1019C', @S,
       IIF(NOT EXISTS (SELECT 1 FROM @Has WHERE List = 'S' AND MabaID = N'ZZ-1019C'), N'PASS', N'FAIL');
INSERT @Out SELECT N'5 sensor list: no logger whose only range is deleted', N'no ZZ-1019X', @S,
       IIF(NOT EXISTS (SELECT 1 FROM @Has WHERE List = 'S' AND MabaID = N'ZZ-1019X'), N'PASS', N'FAIL');
INSERT @Out SELECT N'6 logger list unchanged (connectable only)', N'ZZ-1019C', @L,
       IIF(@L = N'ZZ-1019C', N'PASS', N'FAIL');
INSERT @Out SELECT N'7 logger list unfiltered unchanged', N'ZZ-1019C,ZZ-1019L,ZZ-1019M,ZZ-1019X', @U,
       IIF(@U = N'ZZ-1019C,ZZ-1019L,ZZ-1019M,ZZ-1019X', N'PASS', N'FAIL');
INSERT @Out SELECT N'8 sensor list: only sensors and loggers with a live range', N'0 other rows', CONCAT(@Bad, N' of ', @Total),
       IIF(@Bad = 0 AND @Total > 0, N'PASS', N'FAIL');

DECLARE @A NVARCHAR(100) = ISNULL((SELECT STRING_AGG(MabaID, N',') WITHIN GROUP (ORDER BY MabaID) FROM @Has WHERE List = 'A'), N'none');
INSERT @Out SELECT N'9 full list (no class) has the merged logger', N'ZZ-1019C,ZZ-1019M,ZZ-1019S', @A,
       IIF(@A = N'ZZ-1019C,ZZ-1019M,ZZ-1019S', N'PASS', N'FAIL');
INSERT @Out SELECT N'10 save the merged logger as a sensor', N'saved', ISNULL(LEFT(@SaveErr, 100), N'saved'),
       IIF(@SaveErr IS NULL, N'PASS', N'FAIL');
INSERT @Out SELECT N'11 it comes back as a configured sensor', N'1 or more rows', ISNULL(CAST(@Configured AS NVARCHAR(10)), N'not read'),
       IIF(@Configured >= 1, N'PASS', N'FAIL');
INSERT @Out SELECT N'12 a plain logger as the sensor is refused', N'51000', ISNULL(CAST(@RefuseErr AS NVARCHAR(10)), N'saved'),
       IIF(@RefuseErr = 51000, N'PASS', N'FAIL');

INSERT @Out SELECT N'rolled back', N'0', CAST(COUNT(*) AS NVARCHAR(10)), IIF(COUNT(*) = 0, N'PASS', N'FAIL')
FROM dbo.MeasurementDevices WHERE MabaID LIKE N'ZZ-1019%';

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
