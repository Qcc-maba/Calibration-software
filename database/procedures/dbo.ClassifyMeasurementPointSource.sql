/*
    dbo.ClassifyMeasurementPointSource                                                    MBA-1039
    ---------------------------------------------------------------------------------------------
    Fills dbo.MeasurmentPointsToOrderDetailsItems.PointSource for the rows written before the column
    existed (database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql), so the
    chamber screens stop showing the sensors table's rows on lines that have both.

    Nothing recorded the writer, so it is read from what each writer stores, and only what no other
    writer can put on a chamber row:

      3  the temperature ranges (dbo.SaveCalibrationFilterValueV2): at (0,0), channel 0, and named
         after its own NominalValue ("200" for 200).
      2  the sensors table (...V2): at (0,0), and either
           - no name (the chamber save numbers every point it stores, MBA-902), or
           - on a placeholder (channel 99 or NO_SENSOR) and carrying a value the chamber save never
             writes: SerialNumber, MbaReportNumber, Tolerance or NominalValue.
         Those four alone do not decide it (review of PR #146): dbo.AssignProductIdentificationData
         writes SerialNumber onto every point row of a device, and ...V2 rewrites all four on any row
         the sensors table re-saves, chamber rows included. So a named row on a real channel is
         never moved by them.
      1  everything else: the chamber diagram. A row this rule cannot place stays on the chamber
         screens, where it is today, rather than disappearing from them.

    Not decided by position alone: PROD holds 12 chamber T-points at (0,0) on real channels
    (2026-12-20). Nor by name alone: the range rows are named.

    @Apply = 0 (default) reports the counts per class and lists every NAMED row it would move out of
    the chamber, for a person to check, and changes nothing. Rows already classified are never
    touched, so a second run reports zero. Deleted rows are classified too: a soft-deleted row can
    be restored. @OrderDetailsItemId limits the run to one device, and @Quiet = 1 returns nothing
    (the test uses both).

    Run after the column, on the local test copy first, then STAGE, then PROD.
*/
CREATE OR ALTER PROCEDURE dbo.ClassifyMeasurementPointSource
    @Apply BIT = 0,
    @OrderDetailsItemId INT = NULL,
    @Quiet BIT = 0   -- no result sets (the test calls it and reads the rows)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @NoSensor TABLE (Id INT PRIMARY KEY);
    INSERT @NoSensor (Id) SELECT md.ID FROM dbo.MeasurementDevices AS md WHERE md.MabaID = N'NO_SENSOR';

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
                   OR (    (mp.ChannelNumber = 99 OR mp.SensorMeasurementDeviceId IN (SELECT Id FROM @NoSensor))
                       AND (   NULLIF(LTRIM(RTRIM(mp.SerialNumber)), N'') IS NOT NULL
                            OR NULLIF(LTRIM(RTRIM(mp.MbaReportNumber)), N'') IS NOT NULL
                            OR mp.Tolerance IS NOT NULL
                            OR mp.NominalValue IS NOT NULL)))
               THEN 2
             ELSE 1
           END AS NewSource
    INTO #Plan
    FROM dbo.MeasurmentPointsToOrderDetailsItems AS mp
    WHERE mp.PointSource IS NULL
      AND (@OrderDetailsItemId IS NULL OR mp.OrderDetailsItemId = @OrderDetailsItemId);

    IF @Quiet = 0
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
        DECLARE @Classified INT = @@ROWCOUNT;
        COMMIT;
        IF @Quiet = 0 SELECT @Classified AS RowsClassified;
    END
    ELSE IF @Quiet = 0
        /* every NAMED live row that would leave the chamber screens: the ones a person should check */
        SELECT mp.OrderDetailsItemId, mp.MeasurmentPointsToOrderDetailsItemId AS PointId, p.NewSource,
               mp.MeasurmentPointName, mp.ChannelNumber, mp.SensorMeasurementDeviceId,
               mp.NominalValue, mp.SerialNumber, mp.MbaReportNumber, mp.Tolerance
        FROM #Plan AS p
        JOIN dbo.MeasurmentPointsToOrderDetailsItems AS mp ON mp.MeasurmentPointsToOrderDetailsItemId = p.PointId
        WHERE p.IsDeleted = 0 AND p.NewSource <> 1
          AND LTRIM(RTRIM(ISNULL(mp.MeasurmentPointName, N''))) <> N''
        ORDER BY mp.OrderDetailsItemId, mp.MeasurmentPointsToOrderDetailsItemId;
END
GO
