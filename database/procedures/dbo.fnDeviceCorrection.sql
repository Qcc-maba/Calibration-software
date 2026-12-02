/*
    dbo.fnDeviceCorrection                                                               MBA-950
    ---------------------------------------------------------------------------------------------
    A device's reading with its certificate deviation removed, for any quantity and any
    certificate shape. The one place compensation is computed; dbo.fnMasterValueAfterCorrection
    and dbo.fnHumidityAfterCorrection are now thin wrappers over it, kept so their callers do not
    change.

    Which certificate
    -----------------
    dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @MeasurementId): the newest live set
    of that quantity; with @MeasurementId NULL, the newest one-axis set of any quantity.

    How, by the set's dbo.CorrectionMethods
    ---------------------------------------
    1 Interpolation1D  dbo.fnDeviceCorrection1D(@Reading)
    2 Interpolation2D  dbo.fnDeviceCorrection2D(@Reading, @Condition)

    @Condition is the second axis, e.g. the master's compensated temperature for a humidity
    reading. Ignored by a one-axis certificate.

    Output: no row when the device has no certificate for the quantity, or @Reading is NULL.
    ------
    Deviation       full precision
    CorrectedExact  @Reading - Deviation, full precision. Use this for anything stored or
                    calculated on.
    Corrected       the same, rounded to the reading's own decimals but never fewer than 3
                    (MBA-811: deviations run from about 0.001 to 2, so rounding to the reading's 0
                    decimals erased the correction). A DECIMAL cannot tell 10 from 10.00, so the
                    decimals are inferred by dropping trailing zeros.
    ReadingDecimals
    OutOfRange, Extrapolated, CertificateTop, LowestPoint, PointCount, ConditionUsed
                    from the method's function
    Method          'segment' | 'single' | 'triangle' | 'line' | 'needs-condition'
    CorrectionMethod  dbo.CorrectionMethods.Code
    UsedMeasurementId, ConditionMeasurementId, DeviceCorrectionSetId, CorVersion
*/
CREATE OR ALTER FUNCTION dbo.fnDeviceCorrection
(
    @MeasurementDevicesId INT,
    @MeasurementId        INT,
    @Reading              DECIMAL(18,6),
    @Condition            DECIMAL(18,6)
)
RETURNS TABLE
AS
RETURN
(
    WITH Chosen AS
    (
        SELECT c.* FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @MeasurementId) AS c
        WHERE @Reading IS NOT NULL
    ),
    /* how many decimals the reading itself carries, once trailing zeros are dropped */
    Scale AS
    (
        SELECT Decimals = CASE WHEN CHARINDEX('.', t.txt) = 0 THEN 0
                               ELSE LEN(t.txt) - CHARINDEX('.', t.txt) END
        FROM (SELECT s1 = CAST(@Reading AS NVARCHAR(40))) AS a
        CROSS APPLY (SELECT txt = CASE WHEN CHARINDEX('.', a.s1) = 0 THEN a.s1
                                       ELSE LEFT(a.s1, LEN(REPLACE(RTRIM(REPLACE(a.s1, '0', ' ')), ' ', '0'))) END) AS b
        CROSS APPLY (SELECT txt = CASE WHEN RIGHT(b.txt, 1) = '.' THEN LEFT(b.txt, LEN(b.txt) - 1) ELSE b.txt END) AS t
    )
    SELECT Deviation       = CAST(r.Deviation AS DECIMAL(18,6)),
           CorrectedExact  = CAST(@Reading - r.Deviation AS DECIMAL(18,6)),
           Corrected       = CAST(ROUND(@Reading - r.Deviation,
                                        CASE WHEN sc.Decimals < 3 THEN 3 ELSE sc.Decimals END) AS DECIMAL(18,6)),
           ReadingDecimals = sc.Decimals,
           r.OutOfRange,
           r.Extrapolated,
           CertificateTop  = CAST(r.CertificateTop AS DECIMAL(18,6)),
           LowestPoint     = CAST(r.LowestPoint AS DECIMAL(18,6)),
           r.PointCount,
           r.Method,
           r.ConditionUsed,
           CorrectionMethod       = m.Code,
           UsedMeasurementId      = ch.MeasurementId,
           ch.ConditionMeasurementId,
           ch.DeviceCorrectionSetId,
           ch.CorVersion
    FROM Chosen AS ch
    JOIN dbo.CorrectionMethods AS m ON m.CorrectionMethodId = ch.CorrectionMethodId
    CROSS JOIN Scale AS sc
    OUTER APPLY dbo.fnDeviceCorrection1D(CASE WHEN ch.CorrectionMethodId = 1 THEN ch.DeviceCorrectionSetId END,
                                         @Reading) AS d1
    OUTER APPLY dbo.fnDeviceCorrection2D(CASE WHEN ch.CorrectionMethodId = 2 THEN ch.DeviceCorrectionSetId END,
                                         @Reading, @Condition) AS d2
    CROSS APPLY (SELECT Deviation      = COALESCE(d1.Deviation, d2.Deviation),
                        OutOfRange     = COALESCE(d1.OutOfRange, d2.OutOfRange),
                        Extrapolated   = COALESCE(d1.Extrapolated, d2.Extrapolated),
                        CertificateTop = COALESCE(d1.CertificateTop, d2.CertificateTop),
                        LowestPoint    = COALESCE(d1.LowestPoint, d2.LowestPoint),
                        PointCount     = COALESCE(d1.PointCount, d2.PointCount),
                        Method         = COALESCE(d1.Method, d2.Method),
                        ConditionUsed  = d2.ConditionUsed) AS r
);
GO
