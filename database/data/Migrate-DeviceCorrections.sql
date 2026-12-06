/*
    Migrate-DeviceCorrections.sql                                                        MBA-950
    ---------------------------------------------------------------------------------------------
    Copies every certificate from the two old correction tables into dbo.DeviceCorrectionSets /
    dbo.DeviceCorrectionPoints. Reads the old tables only; they stay as they are until every
    reader has moved (then they are renamed, then dropped).

    Deploy order: the new tables and functions, then the new stg.MergeMeasurementDevicesCorrection
    (so a certificate the hourly sync brings meanwhile lands in the new tables), then this script,
    then the readers and writers that switch over.

    Run with @Apply = 0 first (the default): it reports what it would write and writes nothing.
    Re-running after @Apply = 1 writes nothing more: every set carries its origin in LegacyKey,
    and a key already present is skipped.

    Why it is safe to turn ranges into points (measured on PROD 2026-12-01/02)
    --------------------------------------------------------------------------
    A range row is a straight line from Value1 to Value2, given as an equation text. Its two ends
    are therefore two points, and the line between them is exactly what interpolating between the
    points gives. Where one range ends the next starts: across all 6,250 certificates on PROD
    there is no gap (STAGE has one, 21-91: 253.71 then 263.71), and in the newest versions the two lines meet within 0.001 at every join but one
    (device 2298, a -200/-100 jump on a broken row). So each range contributes the point at its
    Value1, the last range also the point at its Value2, and the deviation at each is the range's
    OWN equation evaluated there - what dbo.fnMasterValueAfterCorrection computes.

    Edge cases, all measured on PROD
    --------------------------------
    * 15 ranges overlap the next one (older versions). The old function used the range starting
      highest at or below the reading, so the overlapped tail was never read: dropping it loses
      nothing. Only Value1 points are taken, plus the end of a range that nothing starts inside
      or at: the highest range, or one followed by a gap. Inside a gap the old function continued
      the lower range's line and then jumped; the points bridge it with a straight line instead.
      Both agree at every certificate point.
    * 1 certificate repeats a Value1. The lowest row ID is kept.
    * 19 rows have no device (MeasurementDevicesId NULL, stranded by the sync). Skipped: nothing
      can read them.
    * Rows whose equation does not parse are skipped; a certificate left with no rows is skipped.
    * 'Carried forward from version N' rows (MBA-816 copied other quantities into each new
      version) are skipped: they repeat a certificate already copied, and the new tables version
      each quantity on its own. Their versions still count for the superseded rule below, which
      they kept alive under the old rule. None on PROD or STAGE (2026-12-02).

    What the copy deliberately does NOT reproduce, so that no reading changes
    -------------------------------------------------------------------------
    The old function took the newest version of the whole DEVICE. A quantity missing from that
    version was dead, even though older versions held it. The new tables keep each quantity's own
    newest certificate, so those dead certificates would come back to life. They are copied with
    IsDeleted = 1 and the reason in Note. On PROD: 9 quantities on 9 devices (21-112, 21-117,
    21-205, 21-250 Ohm, 21-566, 99-99, and 21-9999, 30-1165-1, 30-300-1 %RH).

    One certificate changes on purpose: a one-axis %RH certificate whose range goes below 0 is a
    temperature certificate saved as humidity (MBA-950, comment 38555 to Nofar). The old
    humidity function read such a curve over temperature; the new tables have no such rule. It is
    copied with IsDeleted = 1. On PROD this is 30-1187-2 version 2 (active today), so that
    logger's humidity falls back to its real humidity certificate, version 1 (17.02.2025).
    30-1165-1 and 30-300-1's are already dead by the rule above.

    Version numbers
    ---------------
    CorVersion stays numbered across the device. Sets from the range table keep their version.
    Humidity points (dbo.MeasurementDevicesHumidityCorrections, versioned on their own) are placed
    after the device's range versions: version = highest range version + points version, so they
    are newer than any old humidity curve of the device, which is the order
    dbo.fnHumidityAfterCorrection gave them (points first, curve only when there are none).

    Output: one summary row per category, then (dry run) a sample of the sets it would write.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;

DECLARE @Apply BIT = 0;

/* dbo.Measurements is numbered differently on the two servers: resolve by name */
DECLARE @RhId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);
DECLARE @TempId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
IF @RhId IS NULL OR @TempId IS NULL
    THROW 51000, 'Measurements has no percent RH or degree C row.', 1;

/* ------------------------------------------------------------------ the range table */
DROP TABLE IF EXISTS #Rng;
SELECT c.ID, Dev = c.MeasurementDevicesId, Qty = c.MeasurementId, Ver = c.CorVersion,
       V1 = CAST(c.Value1 AS DECIMAL(18,6)), V2 = CAST(c.Value2 AS DECIMAL(18,6)),
       e.Coef, e.Const, c.Equation, c.UnitID, c.MainCategoryId, c.Note, c.UpdateUserID, c.CreatedDate,
       c.MeasurementDevicesCorrectionsSourceId AS SourceId,
       IsCarried = CASE WHEN c.Note LIKE N'Carried forward from version%' THEN 1 ELSE 0 END,
       Rn = ROW_NUMBER() OVER (PARTITION BY c.MeasurementDevicesId, c.MeasurementId, c.CorVersion, CAST(c.Value1 AS DECIMAL(18,6))
                               ORDER BY c.ID)
INTO #Rng
FROM dbo.MeasurementDevicesCorrections AS c
OUTER APPLY dbo.fnParseCorrectionEquation(c.Equation) AS e
WHERE ISNULL(c.IsDeleted, 0) = 0;

DECLARE @Skipped TABLE (Category NVARCHAR(60), N INT);
INSERT @Skipped SELECT N'range rows: no device', COUNT(*) FROM #Rng WHERE Dev IS NULL;
INSERT @Skipped SELECT N'range rows: equation does not parse', COUNT(*) FROM #Rng WHERE Dev IS NOT NULL AND (Coef IS NULL OR Const IS NULL);
INSERT @Skipped SELECT N'range rows: carried forward copies', COUNT(*) FROM #Rng WHERE Dev IS NOT NULL AND IsCarried = 1;
INSERT @Skipped SELECT N'range rows: repeated Value1', COUNT(*) FROM #Rng WHERE Dev IS NOT NULL AND Rn > 1;

/* Every version the old device-wide rule saw, taken BEFORE any row is dropped below: carried
   forward copies kept their quantity alive in the device's newest version, and versions the hourly
   sync already copied still count as the device's newest. The superseded rule reads this, not
   #Set (PR #82 review). Only rows the old function ranked: it ignored a NULL Equation, so a
   version made only of those never hid an older certificate (none on STAGE or PROD, 2026-12-02). */
DROP TABLE IF EXISTS #Ver;
SELECT DISTINCT Dev, Qty, Ver INTO #Ver FROM #Rng WHERE Dev IS NOT NULL AND Equation IS NOT NULL;

DELETE #Rng WHERE Dev IS NULL OR Coef IS NULL OR Const IS NULL OR IsCarried = 1 OR Rn > 1;

/* already copied by the new hourly sync (stg.MergeMeasurementDevicesCorrection), which is deployed
   BEFORE this script so that no certificate arriving in between is missed. Its whole version goes:
   the sync built that certificate itself. */
INSERT @Skipped SELECT N'range rows: already copied by the hourly sync', COUNT(*)
FROM #Rng AS r
WHERE EXISTS (SELECT 1 FROM #Rng AS x
              JOIN dbo.DeviceCorrectionPoints AS p ON p.SourceRowId = x.SourceId
              JOIN dbo.DeviceCorrectionSets AS s ON s.DeviceCorrectionSetId = p.DeviceCorrectionSetId
                                                AND s.LegacyKey IS NULL
              WHERE x.Dev = r.Dev AND x.Qty = r.Qty AND x.Ver = r.Ver);
DELETE r FROM #Rng AS r
WHERE EXISTS (SELECT 1 FROM #Rng AS x
              JOIN dbo.DeviceCorrectionPoints AS p ON p.SourceRowId = x.SourceId
              JOIN dbo.DeviceCorrectionSets AS s ON s.DeviceCorrectionSetId = p.DeviceCorrectionSetId
                                                AND s.LegacyKey IS NULL
              WHERE x.Dev = r.Dev AND x.Qty = r.Qty AND x.Ver = r.Ver);

/* one set per device, quantity and version */
DROP TABLE IF EXISTS #Set;
SELECT r.Dev, r.Qty, r.Ver,
       LegacyKey    = CONCAT(N'MDC:', r.Dev, N'/', r.Qty, N'/', r.Ver),
       SourceSystem = CASE WHEN MAX(r.SourceId) IS NOT NULL THEN N'MABA2000' ELSE N'Calibration' END,
       UnitID = MAX(r.UnitID), MainCategoryId = MAX(r.MainCategoryId),
       Note = MAX(r.Note), UpdateUserID = MAX(r.UpdateUserID), CreatedDate = MIN(r.CreatedDate),
       MinV1 = MIN(r.V1),
       Retire = CAST(NULL AS NVARCHAR(300))
INTO #Set
FROM #Rng AS r
GROUP BY r.Dev, r.Qty, r.Ver;

/* dead under the old device-wide rule: the quantity is missing from the device's newest version */
UPDATE s SET Retire = CONCAT(N'MBA-950 migration: superseded - device version ', d.DevMax,
                             N' has no certificate of this quantity, so the old rule never read it')
FROM #Set AS s
JOIN (SELECT Dev, DevMax = MAX(Ver) FROM #Ver GROUP BY Dev) AS d ON d.Dev = s.Dev
JOIN (SELECT Dev, Qty, QtyMax = MAX(Ver) FROM #Ver GROUP BY Dev, Qty) AS q ON q.Dev = s.Dev AND q.Qty = s.Qty
WHERE q.QtyMax < d.DevMax;

/* a one-axis %RH certificate below 0 is a temperature certificate saved as humidity (38555) */
UPDATE #Set SET Retire = N'MBA-950 migration: temperature values saved as percent RH (range below 0), see MBA-950 comment 38555'
WHERE Qty = @RhId AND MinV1 < 0 AND Retire IS NULL;

DROP TABLE IF EXISTS #Pt;
/* the start of every range, at its own equation */
SELECT r.Dev, r.Qty, r.Ver, Ref = r.V1, Dev6 = CAST(r.Coef * CAST(r.V1 AS FLOAT) + r.Const AS DECIMAL(18,6)),
       SourceRowId = r.SourceId
INTO #Pt
FROM #Rng AS r
UNION ALL
/* and the end of a range when no other range starts inside it or at its end: the highest
   range, and a range followed by a gap. A range that the next one overlaps or joins gives none. */
SELECT r.Dev, r.Qty, r.Ver, r.V2, CAST(r.Coef * CAST(r.V2 AS FLOAT) + r.Const AS DECIMAL(18,6)), NULL
FROM #Rng AS r
WHERE r.V2 > r.V1
  AND NOT EXISTS (SELECT 1 FROM #Rng AS h WHERE h.Dev = r.Dev AND h.Qty = r.Qty AND h.Ver = r.Ver
                                            AND h.V1 > r.V1 AND h.V1 <= r.V2);

/* ------------------------------------------------------------------ the humidity points table */
DROP TABLE IF EXISTS #HSet;
SELECT h.MeasurementDevicesId AS Dev, HVer = h.CorVersion,
       Ver = ISNULL((SELECT MAX(v.Ver) FROM (SELECT s.Ver FROM #Set AS s WHERE s.Dev = h.MeasurementDevicesId
                                            UNION ALL
                                            SELECT d.CorVersion FROM dbo.DeviceCorrectionSets AS d
                                            WHERE d.MeasurementDevicesId = h.MeasurementDevicesId
                                              AND d.LegacyKey IS NULL) AS v), 0) + h.CorVersion,
       LegacyKey = CONCAT(N'MDHC:', h.MeasurementDevicesId, N'/', h.CorVersion),
       Note = MAX(h.Note), UpdateUserID = MAX(h.UpdateUserID), CreatedDate = MIN(h.CreatedDate)
INTO #HSet
FROM dbo.MeasurementDevicesHumidityCorrections AS h
WHERE h.IsDeleted = 0
GROUP BY h.MeasurementDevicesId, h.CorVersion;

/* ------------------------------------------------------------------ report */
DECLARE @Report TABLE (Category NVARCHAR(80), N INT);
INSERT @Report SELECT Category, N FROM @Skipped;
INSERT @Report SELECT N'range certificates to copy (sets)', COUNT(*) FROM #Set WHERE LegacyKey NOT IN (SELECT LegacyKey FROM dbo.DeviceCorrectionSets WHERE LegacyKey IS NOT NULL);
INSERT @Report SELECT N'  of which copied as deleted: superseded', COUNT(*) FROM #Set WHERE Retire LIKE N'%superseded%';
INSERT @Report SELECT N'  of which copied as deleted: temperature saved as RH', COUNT(*) FROM #Set WHERE Retire LIKE N'%saved as percent RH%';
INSERT @Report SELECT N'range points to copy', COUNT(*) FROM #Pt AS p
    WHERE CONCAT(N'MDC:', p.Dev, N'/', p.Qty, N'/', p.Ver) NOT IN (SELECT LegacyKey FROM dbo.DeviceCorrectionSets WHERE LegacyKey IS NOT NULL);
INSERT @Report SELECT N'humidity points certificates to copy (sets)', COUNT(*) FROM #HSet WHERE LegacyKey NOT IN (SELECT LegacyKey FROM dbo.DeviceCorrectionSets WHERE LegacyKey IS NOT NULL);
INSERT @Report SELECT N'humidity points to copy', COUNT(*) FROM dbo.MeasurementDevicesHumidityCorrections AS h
    WHERE h.IsDeleted = 0
      AND CONCAT(N'MDHC:', h.MeasurementDevicesId, N'/', h.CorVersion) NOT IN (SELECT LegacyKey FROM dbo.DeviceCorrectionSets WHERE LegacyKey IS NOT NULL);
INSERT @Report SELECT N'already copied (skipped)', COUNT(*) FROM dbo.DeviceCorrectionSets WHERE LegacyKey IS NOT NULL;

/* ------------------------------------------------------------------ write */
IF @Apply = 1
BEGIN
    BEGIN TRANSACTION;

    DECLARE @NewSets TABLE (DeviceCorrectionSetId INT, LegacyKey NVARCHAR(60));

    INSERT dbo.DeviceCorrectionSets
          (MeasurementDevicesId, MeasurementId, ConditionMeasurementId, CorrectionMethodId, CorVersion,
           SourceSystem, SourceCorVersion, LegacyKey, UnitID, MainCategoryId, Note, UpdateUserID,
           CreatedDate, IsDeleted)
    OUTPUT inserted.DeviceCorrectionSetId, inserted.LegacyKey INTO @NewSets
    SELECT s.Dev, s.Qty, NULL, 1, s.Ver,
           s.SourceSystem, CASE WHEN s.SourceSystem = N'MABA2000' THEN s.Ver END, s.LegacyKey,
           s.UnitID, s.MainCategoryId,
           CASE WHEN s.Retire IS NULL THEN s.Note
                ELSE LEFT(CONCAT(s.Retire, CASE WHEN s.Note IS NOT NULL THEN N' | ' END, s.Note), 500) END,
           s.UpdateUserID, ISNULL(s.CreatedDate, GETDATE()),
           CASE WHEN s.Retire IS NULL THEN 0 ELSE 1 END
    FROM #Set AS s
    WHERE NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS x WHERE x.LegacyKey = s.LegacyKey);

    INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference, Reading, SourceRowId)
    SELECT n.DeviceCorrectionSetId, NULL, p.Ref, p.Ref + p.Dev6, p.SourceRowId
    FROM #Pt AS p
    JOIN @NewSets AS n ON n.LegacyKey = CONCAT(N'MDC:', p.Dev, N'/', p.Qty, N'/', p.Ver);

    DELETE @NewSets;

    INSERT dbo.DeviceCorrectionSets
          (MeasurementDevicesId, MeasurementId, ConditionMeasurementId, CorrectionMethodId, CorVersion,
           SourceSystem, LegacyKey, Note, UpdateUserID, CreatedDate, IsDeleted)
    OUTPUT inserted.DeviceCorrectionSetId, inserted.LegacyKey INTO @NewSets
    SELECT h.Dev, @RhId, @TempId, 2, h.Ver, N'Manual', h.LegacyKey, h.Note, h.UpdateUserID,
           ISNULL(h.CreatedDate, GETDATE()), 0
    FROM #HSet AS h
    WHERE NOT EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS x WHERE x.LegacyKey = h.LegacyKey);

    INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference, Reading, SourceRowId)
    SELECT n.DeviceCorrectionSetId, h.Temperature, h.ReferenceHumidity, h.ReadingHumidity, NULL
    FROM dbo.MeasurementDevicesHumidityCorrections AS h
    JOIN @NewSets AS n ON n.LegacyKey = CONCAT(N'MDHC:', h.MeasurementDevicesId, N'/', h.CorVersion)
    WHERE h.IsDeleted = 0;

    COMMIT TRANSACTION;

    INSERT @Report SELECT N'WRITTEN: sets now in DeviceCorrectionSets', COUNT(*) FROM dbo.DeviceCorrectionSets;
    INSERT @Report SELECT N'WRITTEN: points now in DeviceCorrectionPoints', COUNT(*) FROM dbo.DeviceCorrectionPoints;
END;

SELECT Category, N FROM @Report;
