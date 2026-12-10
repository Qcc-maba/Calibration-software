/*
    dbo.fnHumidityAfterCorrection                                              MBA-811, MBA-950
    ---------------------------------------------------------------------------------------------
    The master value after compensation for a HUMIDITY reading: the master's humidity with its
    certificate deviation removed. The humidity counterpart of dbo.fnMasterValueAfterCorrection.

    MBA-950: now a wrapper over dbo.fnDeviceCorrection, which reads the generic correction tables.
    Kept, with the same parameters and output columns, so the read procedures and
    dbo.GetMasterValuesAfterCorrection do not change.

    What the lab defined (Nofar, MBA-950, 38472)
    -------------------------------------------
    Humidity compensation depends strongly on temperature. The temperature input is the master's
    temperature AFTER its own compensation, not the set point. The deviation is interpolated over
    the triangle of certificate points around the reading (dbo.fnDeviceCorrection2D).

    Which certificate
    -----------------
    The master's current %RH certificate (dbo.fnCurrentDeviceCorrectionSet), whichever shape:
      points  a two-axis certificate over (temperature, humidity): Source 'points'
      curve   a one-axis curve over humidity, entered the old way in MABA 2000:
              Source 'curve-humidity', Method 'range'
    Before MBA-950 the two lived in two tables and points always won. Now the newest certificate
    wins; the migration placed every points certificate after the device's curves, so the order is
    the same for what exists today.

    'curve-temperature' is gone. It read a %RH curve whose ranges go below 0 over temperature,
    from the belief that those masters' humidity depends on temperature alone. On STAGE and PROD
    every such curve is a temperature certificate saved as humidity by mistake (MBA-950 comment
    38555); the migration copied them as deleted. A humidity certificate is read over humidity,
    or over temperature and humidity together.

    Without a temperature, a temperature-dependent answer is not given: Deviation NULL and Method
    'needs-temperature', so the screen can say why. A curve, or points taken at one temperature,
    need none.

    Output (unchanged)
    ------
    Deviation, CorrectedExact, Corrected, ReadingDecimals, OutOfRange, Extrapolated,
    CertificateTop, LastCalibratedPoint   as in dbo.fnMasterValueAfterCorrection. For points the
            "top" is the highest reference humidity.
    Source  'points' | 'curve-humidity'
    Method  'triangle' | 'line' | 'single' | 'range' | 'needs-temperature'
    CorVersion, PointCount   of the certificate used (points only)
    TemperatureUsed          the temperature passed in, for points; NULL for a curve

    No row when the master has no humidity certificate: the caller shows a dash.

    An inline function now. Its predecessor was multi-statement, and SQL Server cannot ALTER one
    kind into the other, hence the DROP.

    Covered by database/tests/Test-fnHumidityAfterCorrection.sql.
*/
IF OBJECT_ID('dbo.fnHumidityAfterCorrection', 'TF') IS NOT NULL
    DROP FUNCTION dbo.fnHumidityAfterCorrection;
GO
CREATE OR ALTER FUNCTION dbo.fnHumidityAfterCorrection
(
    @MeasurementDevicesId INT,
    @Temperature          DECIMAL(18,6),   /* the master's temperature after its own compensation */
    @Humidity             DECIMAL(18,6)    /* the master's humidity reading */
)
RETURNS TABLE
AS
RETURN
(
    SELECT f.Deviation,
           f.CorrectedExact,
           f.Corrected,
           f.ReadingDecimals,
           f.OutOfRange,
           f.Extrapolated,
           f.CertificateTop,
           LastCalibratedPoint = CASE WHEN k.IsPoints = 1 THEN f.CertificateTop
                                      WHEN f.PointCount = 1 THEN f.CertificateTop
                                      ELSE (SELECT MAX(p.Reference) FROM dbo.DeviceCorrectionPoints AS p
                                            WHERE p.DeviceCorrectionSetId = f.DeviceCorrectionSetId
                                              AND p.Reference < f.CertificateTop) END,
           Source          = CAST(CASE WHEN k.IsPoints = 1 THEN N'points' ELSE N'curve-humidity' END AS NVARCHAR(20)),
           Method          = CAST(CASE WHEN k.IsPoints = 0 THEN N'range'
                                       WHEN f.Method = N'needs-condition' THEN N'needs-temperature'
                                       ELSE f.Method END AS NVARCHAR(20)),
           CorVersion      = CASE WHEN k.IsPoints = 1 THEN f.CorVersion END,
           PointCount      = CASE WHEN k.IsPoints = 1 THEN f.PointCount END,
           TemperatureUsed = CASE WHEN k.IsPoints = 1 THEN @Temperature END
    FROM dbo.fnDeviceCorrection(
             @MeasurementDevicesId,
             /* %RH is 3 on STAGE and 4 on PROD: resolved by name, as the read procedures do */
             (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID),
             @Humidity,
             @Temperature) AS f
    CROSS APPLY (SELECT IsPoints = CASE WHEN f.CorrectionMethod = N'Interpolation2D' THEN 1 ELSE 0 END) AS k
    WHERE @MeasurementDevicesId IS NOT NULL
);
GO
