/*
    Classify-MeasurementPointSource                                                       MBA-1039
    ---------------------------------------------------------------------------------------------
    Fills dbo.MeasurmentPointsToOrderDetailsItems.PointSource for the rows written before the column
    existed (database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql), so the
    chamber screens stop showing the sensors table's rows on lines that have both.

    Nothing recorded the writer, so it is read from what each writer stores - and only from that:

      3  the temperature-range dialog (dbo.SaveCalibrationFilterValueV2): at (0,0), channel 0, and
         named after its own NominalValue ("200" for 200).
      2  the sensors table (...V2): at (0,0), and either no name, or a value only V2 writes -
         SerialNumber, MbaReportNumber, Tolerance or NominalValue. The chamber save never writes any
         of the four, and its points are placed on the diagram.
      1  everything else: the chamber diagram. Kept as it is today, so a row this rule cannot place
         stays on the chamber screens (where it was) rather than disappearing from them.

    Not decided by position alone: PROD holds 12 chamber T-points at (0,0) on real channels
    (2026-12-20). Nor by name alone: the range dialog's rows are named.

    Rows already classified are never touched, so a second run reports zero.
    @Apply = 0 (default) reports the counts per class and a sample, and changes nothing.
    Deleted rows are classified too: a soft-deleted row can be restored.

    Run on the local CalibratorStageTest first, then STAGE, then PROD, each after
    database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

IF COL_LENGTH('dbo.MeasurmentPointsToOrderDetailsItems', 'PointSource') IS NULL
    THROW 51000, 'Deploy database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql first.', 1;

DROP TABLE IF EXISTS #Plan;
SELECT mp.MeasurmentPointsToOrderDetailsItemId AS PointId,
       mp.OrderDetailsItemId,
       mp.IsDeleted,
       CASE
         WHEN mp.MeasurmentPointCoordX = 0 AND mp.MeasurmentPointCoordY = 0
          AND mp.ChannelNumber = 0
          AND TRY_CAST(mp.MeasurmentPointName AS FLOAT) IS NOT NULL
          AND mp.NominalValue IS NOT NULL
          AND TRY_CAST(mp.MeasurmentPointName AS FLOAT) = CAST(mp.NominalValue AS FLOAT)
           THEN 3
         WHEN mp.MeasurmentPointCoordX = 0 AND mp.MeasurmentPointCoordY = 0
          AND (   LTRIM(RTRIM(ISNULL(mp.MeasurmentPointName, N''))) = N''
               OR NULLIF(LTRIM(RTRIM(mp.SerialNumber)), N'') IS NOT NULL
               OR NULLIF(LTRIM(RTRIM(mp.MbaReportNumber)), N'') IS NOT NULL
               OR mp.Tolerance IS NOT NULL
               OR mp.NominalValue IS NOT NULL)
           THEN 2
         ELSE 1
       END AS NewSource
INTO #Plan
FROM dbo.MeasurmentPointsToOrderDetailsItems AS mp
WHERE mp.PointSource IS NULL;

SELECT p.NewSource,
       CASE p.NewSource WHEN 1 THEN 'chamber diagram' WHEN 2 THEN 'sensors table' ELSE 'temperature range' END AS Writer,
       SUM(CASE WHEN p.IsDeleted = 0 THEN 1 ELSE 0 END) AS LiveRows,
       SUM(CASE WHEN p.IsDeleted = 1 THEN 1 ELSE 0 END) AS DeletedRows,
       COUNT(DISTINCT CASE WHEN p.IsDeleted = 0 THEN p.OrderDetailsItemId END) AS LiveLines
FROM #Plan AS p
GROUP BY p.NewSource
ORDER BY p.NewSource;

IF @Apply = 1
BEGIN
    BEGIN TRAN;
    UPDATE mp
    SET PointSource = p.NewSource
    FROM dbo.MeasurmentPointsToOrderDetailsItems AS mp
    JOIN #Plan AS p ON p.PointId = mp.MeasurmentPointsToOrderDetailsItemId
    WHERE mp.PointSource IS NULL;   -- never overwrite a source a writer stamped meanwhile
    SELECT @@ROWCOUNT AS RowsClassified;
    COMMIT;
END
ELSE
    /* the rows that leave the chamber screens, on lines that also have chamber rows - the ones to eyeball */
    SELECT TOP (50) mp.OrderDetailsItemId, mp.MeasurmentPointsToOrderDetailsItemId AS PointId, p.NewSource,
           mp.MeasurmentPointName, mp.ChannelNumber, mp.SensorMeasurementDeviceId, mp.NominalValue, mp.SerialNumber
    FROM #Plan AS p
    JOIN dbo.MeasurmentPointsToOrderDetailsItems AS mp ON mp.MeasurmentPointsToOrderDetailsItemId = p.PointId
    WHERE p.IsDeleted = 0 AND p.NewSource <> 1
      AND EXISTS (SELECT 1 FROM #Plan AS c WHERE c.OrderDetailsItemId = p.OrderDetailsItemId AND c.NewSource = 1 AND c.IsDeleted = 0)
    ORDER BY mp.OrderDetailsItemId, mp.MeasurmentPointsToOrderDetailsItemId;
