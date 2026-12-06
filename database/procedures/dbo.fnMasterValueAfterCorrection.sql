/*
    dbo.fnMasterValueAfterCorrection                                          MBA-811, MBA-950
    ---------------------------------------------------------------------------------------------
    "מד אב אחרי קיזוז" - a master's reading with its certificate deviation applied.

    MBA-950: now a wrapper over dbo.fnDeviceCorrection, which reads the generic correction tables
    (dbo.DeviceCorrectionSets / dbo.DeviceCorrectionPoints). Kept, with the same parameters and
    output columns, so its callers - the read procedures, dbo.GetMasterValuesAfterCorrection and
    the tests - do not change. The arithmetic is unchanged: a certificate migrated from the old
    range table is the same piecewise-linear fit, stored as its points (see
    database/data/Migrate-DeviceCorrections.sql and database/diagnostics/Compare-DeviceCorrection-Legacy.sql:
    on STAGE 15,013 checks agree within 0.001 except one device with a broken row).

    History that still explains the numbers (MBA-811)
    -------------------------------------------------
    * The certificate is a piecewise-linear fit. Nofar caught the first version interpolating the
      wrong thing on master 31-98: a reading of 250 came back as 250.580 where the certificate
      says 250.470.
    * The certificate's top point is inside it (ranges closed at both ends), and beyond the last
      point the fit is continued, not held flat.
    * OutOfRange still marks anything past the certificate, so the screen can warn on a real
      excursion (MBA-475).

    Output columns (unchanged)
    --------------------------
    Deviation
    CorrectedExact   full precision. Use this for anything stored or calculated on.
    Corrected        rounded to the reading's own decimals, but never to fewer than 3.
    ReadingDecimals
    OutOfRange       1 when the reading is outside the certificate's coverage.
    Extrapolated     1 when the reading is beyond the certificate's points and the end segment
                     was continued to reach it.
    CertificateTop   the highest point of the certificate.
    LastCalibratedPoint  the highest point that starts a segment (the old table's highest Value1),
                     which is the point below the top. Nothing in the app reads it.
    UsedMeasurementId

    Exactly one row, all NULL when the master has no certificate for the quantity, as before:
    a caller that CROSS APPLYs this function keeps its row.

    @MeasurementId picks the quantity; NULL means the newest one-axis certificate of any quantity.
    Only one-axis certificates answer here: a humidity certificate of points needs a temperature
    and is read through dbo.fnHumidityAfterCorrection.

    Covered by database/tests/Test-fnMasterValueAfterCorrection.sql.
*/
CREATE OR ALTER FUNCTION dbo.fnMasterValueAfterCorrection
(
    @MeasurementDevicesId INT,
    @Reading              DECIMAL(18,6),
    @MeasurementId        INT = NULL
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
           LastCalibratedPoint = CASE WHEN f.PointCount IS NULL THEN NULL
                                      WHEN f.PointCount = 1 THEN f.CertificateTop
                                      ELSE (SELECT MAX(p.Reference) FROM dbo.DeviceCorrectionPoints AS p
                                            WHERE p.DeviceCorrectionSetId = f.DeviceCorrectionSetId
                                              AND p.Reference < f.CertificateTop) END,
           f.UsedMeasurementId
    FROM (SELECT One = 1) AS one
    LEFT JOIN dbo.fnDeviceCorrection(@MeasurementDevicesId, @MeasurementId, @Reading, NULL) AS f
           ON f.CorrectionMethod = N'Interpolation1D'
);
GO
