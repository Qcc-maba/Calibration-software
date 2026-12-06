/*
    Compare-DeviceCorrection-Legacy.sql                                                  MBA-950
    ---------------------------------------------------------------------------------------------
    The proof step before any reader moves to the new correction tables: for every certificate
    the OLD functions can read, compare their answer with dbo.fnDeviceCorrection's over the
    migrated data. Writes nothing.

    Run after database/data/Migrate-DeviceCorrections.sql (@Apply = 1), while
    dbo.fnMasterValueAfterCorrection and dbo.fnHumidityAfterCorrection still read the old tables.

    Where it looks, per live (device, quantity) of the old range table
    -------------------------------------------------------------------
    every range start, every range end, every range midpoint, 1 below the lowest point and 1 above
    the highest. Quantity given (as every read procedure passes it), and once per device with the
    quantity NULL (the unit-less fallback).
    Humidity: every old %RH curve over humidity through dbo.fnHumidityAfterCorrection, and every
    humidity points certificate at its own points, the centre of its span and its four corners.

    Pass: |deviation difference| <= 0.001, and OutOfRange, Extrapolated, CertificateTop equal.
    Expected differences are listed by device in the result, with the reason:
      - 30-1187-2 %RH: its newest humidity "curve" was temperature values (retired on purpose,
        MBA-950 comment 38555)
      - device 2298: the one join where two neighbouring ranges disagree by 100
*/
SET NOCOUNT ON;

DECLARE @Tol FLOAT = 0.001;
DECLARE @RhId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);

/* the certificates the old functions read: each device's newest version */
DROP TABLE IF EXISTS #Live;
SELECT c.MeasurementDevicesId AS Dev, c.MeasurementId AS Qty, V1 = CAST(c.Value1 AS DECIMAL(18,6)),
       V2 = CAST(c.Value2 AS DECIMAL(18,6))
INTO #Live
FROM dbo.MeasurementDevicesCorrections AS c
WHERE ISNULL(c.IsDeleted, 0) = 0 AND c.Equation IS NOT NULL AND c.MeasurementDevicesId IS NOT NULL
  AND c.CorVersion = (SELECT MAX(x.CorVersion) FROM dbo.MeasurementDevicesCorrections AS x
                      WHERE x.MeasurementDevicesId = c.MeasurementDevicesId AND ISNULL(x.IsDeleted, 0) = 0
                        AND x.Equation IS NOT NULL);

DROP TABLE IF EXISTS #Q;
SELECT DISTINCT Dev, Qty, X INTO #Q
FROM (
    SELECT Dev, Qty, X = V1 FROM #Live
    UNION ALL SELECT Dev, Qty, V2 FROM #Live
    UNION ALL SELECT Dev, Qty, CAST((V1 + V2) / 2 AS DECIMAL(18,6)) FROM #Live
    UNION ALL SELECT Dev, Qty, MIN(V1) - 1 FROM #Live GROUP BY Dev, Qty
    UNION ALL SELECT Dev, Qty, MAX(V2) + 1 FROM #Live GROUP BY Dev, Qty
) AS q;

DROP TABLE IF EXISTS #Cmp;
CREATE TABLE #Cmp (Kind NVARCHAR(20), Dev INT, Qty INT NULL, X DECIMAL(18,6), T DECIMAL(18,6) NULL,
                   OldDev FLOAT NULL, NewDev FLOAT NULL, OldOor BIT NULL, NewOor BIT NULL,
                   OldExt BIT NULL, NewExt BIT NULL, OldTop FLOAT NULL, NewTop FLOAT NULL);

/* one-axis, quantity given. %RH goes through the humidity function below, as the read procedures do */
INSERT #Cmp
SELECT N'1D', q.Dev, q.Qty, q.X, NULL, o.Deviation, n.Deviation, o.OutOfRange, n.OutOfRange,
       o.Extrapolated, n.Extrapolated, o.CertificateTop, n.CertificateTop
FROM #Q AS q
OUTER APPLY dbo.fnMasterValueAfterCorrection(q.Dev, q.X, q.Qty) AS o
OUTER APPLY dbo.fnDeviceCorrection(q.Dev, q.Qty, q.X, NULL) AS n
WHERE q.Qty <> @RhId;

/* one-axis, quantity NULL: once per device, at the midpoints */
INSERT #Cmp
SELECT N'1D-null', l.Dev, NULL, l.X, NULL, o.Deviation, n.Deviation, o.OutOfRange, n.OutOfRange,
       o.Extrapolated, n.Extrapolated, o.CertificateTop, n.CertificateTop
FROM (SELECT DISTINCT Dev, X = CAST((V1 + V2) / 2 AS DECIMAL(18,6)) FROM #Live) AS l
OUTER APPLY dbo.fnMasterValueAfterCorrection(l.Dev, l.X, NULL) AS o
OUTER APPLY dbo.fnDeviceCorrection(l.Dev, NULL, l.X, NULL) AS n;

/* %RH one-axis curves, through the humidity function at a typical 23 degrees */
INSERT #Cmp
SELECT N'RH-curve', q.Dev, q.Qty, q.X, 23, o.Deviation, n.Deviation, o.OutOfRange, n.OutOfRange,
       o.Extrapolated, n.Extrapolated, o.CertificateTop, n.CertificateTop
FROM #Q AS q
OUTER APPLY dbo.fnHumidityAfterCorrection(q.Dev, 23, q.X) AS o
OUTER APPLY dbo.fnDeviceCorrection(q.Dev, @RhId, q.X, 23) AS n
WHERE q.Qty = @RhId;

/* humidity points certificates (newest version), at the points, the centre and the corners */
DROP TABLE IF EXISTS #HQ;
SELECT DISTINCT h.MeasurementDevicesId AS Dev, T = CAST(t.T AS DECIMAL(18,6)), H = CAST(t.H AS DECIMAL(18,6))
INTO #HQ
FROM dbo.MeasurementDevicesHumidityCorrections AS h
JOIN (SELECT MeasurementDevicesId, Ver = MAX(CorVersion), MinT = MIN(Temperature), MaxT = MAX(Temperature),
             MinH = MIN(ReferenceHumidity), MaxH = MAX(ReferenceHumidity)
      FROM dbo.MeasurementDevicesHumidityCorrections WHERE IsDeleted = 0
      GROUP BY MeasurementDevicesId) AS b ON b.MeasurementDevicesId = h.MeasurementDevicesId
CROSS APPLY (VALUES (h.Temperature, h.ReferenceHumidity), ((b.MinT + b.MaxT) / 2, (b.MinH + b.MaxH) / 2),
                    (b.MinT - 5, b.MinH - 5), (b.MinT - 5, b.MaxH + 5), (b.MaxT + 5, b.MinH - 5),
                    (b.MaxT + 5, b.MaxH + 5)) AS t (T, H)
WHERE h.IsDeleted = 0 AND h.CorVersion = b.Ver;

INSERT #Cmp
SELECT N'RH-points', q.Dev, @RhId, q.H, q.T, o.Deviation, n.Deviation, o.OutOfRange, n.OutOfRange,
       o.Extrapolated, n.Extrapolated, o.CertificateTop, n.CertificateTop
FROM #HQ AS q
OUTER APPLY dbo.fnHumidityAfterCorrection(q.Dev, q.T, q.H) AS o
OUTER APPLY dbo.fnDeviceCorrection(q.Dev, @RhId, q.H, q.T) AS n;

DROP TABLE IF EXISTS #Bad;
SELECT c.*, md.MabaID,
       Problem = CASE WHEN c.OldDev IS NULL AND c.NewDev IS NULL THEN NULL
                      WHEN c.OldDev IS NULL OR c.NewDev IS NULL THEN N'answer vs none'
                      WHEN ABS(c.OldDev - c.NewDev) > @Tol THEN N'deviation'
                      WHEN ISNULL(c.OldOor, 0) <> ISNULL(c.NewOor, 0) THEN N'OutOfRange'
                      WHEN ISNULL(c.OldExt, 0) <> ISNULL(c.NewExt, 0) THEN N'Extrapolated'
                      WHEN ABS(ISNULL(c.OldTop, 0) - ISNULL(c.NewTop, 0)) > @Tol THEN N'CertificateTop'
                 END
INTO #Bad
FROM #Cmp AS c
LEFT JOIN dbo.MeasurementDevices AS md ON md.ID = c.Dev;

SELECT Kind, Checked = COUNT(*), Failed = SUM(CASE WHEN Problem IS NOT NULL THEN 1 ELSE 0 END),
       FailedDevices = COUNT(DISTINCT CASE WHEN Problem IS NOT NULL THEN Dev END),
       MaxDeviationDiff = MAX(ABS(ISNULL(OldDev, 0) - ISNULL(NewDev, 0)))
FROM #Bad GROUP BY Kind ORDER BY Kind;

SELECT TOP (60) Kind, MabaID, Dev, Qty, X, T, Problem, OldDev, NewDev, OldOor, NewOor, OldExt, NewExt, OldTop, NewTop
FROM #Bad WHERE Problem IS NOT NULL
ORDER BY ABS(ISNULL(OldDev, 0) - ISNULL(NewDev, 0)) DESC, Kind, Dev, X;
