/*
    MBA-802: PairId marks the two rows (Temperature, RH) that are one measuring point of a humidity
    device; see database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PairId.sql.

    On UPDATE a missing PairId keeps the stored one, unlike the other columns here. An app build
    without pairs sends none, and a save from it must not unpair a humidity device's rows. The app
    never unpairs rows, so nothing needs to clear it.

    PairId is read as text and converted with TRY_CONVERT: a value that is not a GUID is stored as
    no pair rather than failing the whole save with a conversion error. Before anything is written,
    the save is refused (51000) when it would leave more than two live rows of one device sharing a
    PairId, or when a row of a pair has no channel - the INSERT below skips such a row, which would
    store half a pair. The app sends the placeholder channel 99 for "no channel", so it never sends
    NULL. (Review of PR #43.)

    MBA-895: MasterValueIsCompensated (optional, per point) says MasterValue is already after the
    master's offset - a value sent from the sensor graph. See
    database/schema/dbo.MeasurmentPointsToOrderDetailsItems.MasterValueIsCompensated.sql.
    - INSERT: stored as sent; missing = 0.
    - UPDATE: when sent, stored as sent. When missing, the stored flag is kept only while MasterValue,
      the master (SensorMeasurementDeviceId), ChannelNumber and MasterValueUnitId are all unchanged -
      the app re-sends every row on each save, and a re-save must not turn a sent value back into a
      raw one - and cleared otherwise: a value the calibrator types over a sent one is a raw reading
      (Jira 38657), and a value moved to another master was not compensated by it.
    - A row with no MasterValue is never flagged.

    MBA-1030: refuses (55001, dbo.ThrowIfReportResultsLocked) a new point, or a change to a point's readings,
    master, channel, units, nominal value, pair or compensation flag - tolerance, serial and report number may change - while the report is being
    updated (an Open dbo.CalibrationReportRevision).

    MBA-1039: a row this procedure inserts is stamped PointSource = 2 (the sensors table), so the
    chamber screens and the chamber save leave it alone; an UPDATE keeps the row's source. See
    database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql.
*/
CREATE OR ALTER PROCEDURE [dbo].[AssignMeasurmentPointsToOrderDetailsItemsV2]
@LoggedInUserEmail NVARCHAR(255),
@Data NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @LoggedInUserId INT;
    SELECT @LoggedInUserId = ID FROM [dbo].[Users] WHERE Email = @LoggedInUserEmail;

    IF OBJECT_ID('tempdb..#parsedData') IS NOT NULL DROP TABLE #parsedData;

    SELECT 
        d.OrderDetailsItemId,
        c.MeasurmentPointsToOrderDetailsItemId,
        c.MeasurmentPointName,
        c.MeasurmentPointCoordX,
        c.MeasurmentPointCoordY,
        ISNULL(c.SensorMeasurementDeviceId, 843) AS SensorMeasurementDeviceId,
        c.ChannelNumber,
        c.MasterValue,
        c.MasterValueUnitId,
        c.AdditionalValue,
        c.AdditionalValueUnitId,
        c.StabilityValue,
        c.UncertancyValue,
        c.MeasuredValue,
        c.MeasuredValueUnitId,
        c.SerialNumber,  -- UUT Serial Number
        c.MbaReportNumber,
        c.Tolerance,
        c.NominalValue,
        TRY_CONVERT(UNIQUEIDENTIFIER, NULLIF(LTRIM(RTRIM(c.PairId)), N'')) AS PairId,
        c.MasterValueIsCompensated
    INTO #parsedData
    FROM OPENJSON(@Data) 
    WITH (
        OrderDetailsItemId INT,
        Points NVARCHAR(MAX) AS JSON
    ) AS d
    OUTER APPLY OPENJSON(d.Points)
    WITH (
        MeasurmentPointsToOrderDetailsItemId INT,
        MeasurmentPointName NVARCHAR(100),
        MeasurmentPointCoordX DECIMAL(10,4),
        MeasurmentPointCoordY DECIMAL(10,4),
        SensorMeasurementDeviceId INT,
        ChannelNumber INT,
        /* MBA-811: was DECIMAL(10,4) here while the column itself was DECIMAL(10,8).
           Both are now (18,6), matching NominalValue - the value this is compared against. */
        MasterValue DECIMAL(18,6),
        MasterValueUnitId INT,
        AdditionalValue DECIMAL(10,4),
        AdditionalValueUnitId INT,
        StabilityValue DECIMAL(10,4),
        UncertancyValue DECIMAL(10,4),
        MeasuredValue DECIMAL(10,4),
        MeasuredValueUnitId INT,
        SerialNumber NVARCHAR(100),
        MbaReportNumber NVARCHAR(100),
        Tolerance DECIMAL(18,6),
        NominalValue DECIMAL(18,6),
        PairId NVARCHAR(50),
        /* MBA-895: true/false, or missing (NULL) */
        MasterValueIsCompensated BIT
    ) AS c;

    /* 0. MBA-802: refuse a save that would break a Temperature/RH pair, before writing anything. */
    IF EXISTS (SELECT 1 FROM #parsedData WHERE PairId IS NOT NULL AND ChannelNumber IS NULL)
        THROW 51000, 'A row of a Temperature/RH pair has no channel and would not be saved.', 1;

    IF EXISTS (
        SELECT 1
        FROM (
            /* every live row the save leaves with a PairId: the payload's rows, plus stored rows of
               the same devices that the payload does not touch */
            SELECT src.OrderDetailsItemId,
                   COALESCE(src.PairId, dest.PairId) AS PairId
            FROM #parsedData AS src
            LEFT JOIN [dbo].[MeasurmentPointsToOrderDetailsItems] AS dest
                ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
               AND dest.IsDeleted = 0
            UNION ALL
            SELECT stored.OrderDetailsItemId, stored.PairId
            FROM [dbo].[MeasurmentPointsToOrderDetailsItems] AS stored
            WHERE stored.IsDeleted = 0
              AND stored.PairId IS NOT NULL
              AND stored.OrderDetailsItemId IN (SELECT OrderDetailsItemId FROM #parsedData)
              AND NOT EXISTS (SELECT 1 FROM #parsedData AS p
                              WHERE p.MeasurmentPointsToOrderDetailsItemId = stored.MeasurmentPointsToOrderDetailsItemId)
        ) AS afterSave
        WHERE afterSave.PairId IS NOT NULL
        GROUP BY afterSave.OrderDetailsItemId, afterSave.PairId
        HAVING COUNT(*) > 2
    )
        THROW 51000, 'More than two rows of one device would share a Temperature/RH pair.', 1;

    /* 0b. MBA-1030: a report being updated keeps its results. The sensors table sends every row of
       the device on each save, so the lock looks at what would actually change: a new point, or a
       stored point whose readings, master, channel, units, nominal value or pair differ. Tolerance,
       serial number and report number may change (tolerance is what a correction is for). Values are
       compared at the precision this procedure reads them with (the OPENJSON types above). */
    DECLARE @LockedItems NVARCHAR(MAX) =
        (SELECT STRING_AGG(CAST(x.OrderDetailsItemId AS NVARCHAR(MAX)), N',')
         FROM (SELECT DISTINCT src.OrderDetailsItemId
               FROM #parsedData AS src
               LEFT JOIN [dbo].[MeasurmentPointsToOrderDetailsItems] AS dest
                   ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
                  AND dest.IsDeleted = 0
               WHERE EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision] AS rv
                             WHERE rv.OrderDetailsItemId = src.OrderDetailsItemId AND rv.Status = N'Open')
                 AND (   (dest.MeasurmentPointsToOrderDetailsItemId IS NULL AND src.ChannelNumber IS NOT NULL)
                      OR (dest.MeasurmentPointsToOrderDetailsItemId IS NOT NULL
                          AND NOT EXISTS (
                              SELECT dest.ChannelNumber, dest.SensorMeasurementDeviceId,
                                     CAST(dest.MasterValue AS DECIMAL(18,6)), dest.MasterValueUnitId,
                                     CAST(dest.AdditionalValue AS DECIMAL(10,4)), dest.AdditionalValueUnitId,
                                     CAST(dest.StabilityValue AS DECIMAL(10,4)), CAST(dest.UncertancyValue AS DECIMAL(10,4)),
                                     CAST(dest.MeasuredValue AS DECIMAL(10,4)), dest.MeasuredValueUnitId,
                                     CAST(dest.NominalValue AS DECIMAL(18,6)), dest.PairId,
                                     ISNULL(dest.MasterValueIsCompensated, 0)
                              INTERSECT
                              SELECT src.ChannelNumber, src.SensorMeasurementDeviceId,
                                     src.MasterValue, src.MasterValueUnitId,
                                     src.AdditionalValue, src.AdditionalValueUnitId,
                                     src.StabilityValue, src.UncertancyValue,
                                     src.MeasuredValue, src.MeasuredValueUnitId,
                                     src.NominalValue, COALESCE(src.PairId, dest.PairId),
                                     /* the flag the UPDATE below would store (MBA-895): it decides
                                        whether the master's correction is applied again - review of PR #134 */
                                     CASE WHEN src.MasterValue IS NULL THEN 0
                                          WHEN src.MasterValueIsCompensated IS NOT NULL THEN src.MasterValueIsCompensated
                                          ELSE ISNULL(dest.MasterValueIsCompensated, 0) END)))) AS x);

    IF @LockedItems IS NOT NULL
        EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemIds = @LockedItems;

    /* 1. UPDATE existing measurement points */
    UPDATE dest
    SET  dest.ChannelNumber             = src.ChannelNumber
        ,dest.SensorMeasurementDeviceId = src.SensorMeasurementDeviceId
        ,dest.MasterValue               = src.MasterValue
        ,dest.MasterValueUnitId         = src.MasterValueUnitId
        ,dest.AdditionalValue           = src.AdditionalValue
        ,dest.AdditionalValueUnitId     = src.AdditionalValueUnitId
        ,dest.StabilityValue            = src.StabilityValue
        ,dest.UncertancyValue           = src.UncertancyValue
        ,dest.MeasuredValue             = src.MeasuredValue
        ,dest.MeasuredValueUnitId       = src.MeasuredValueUnitId
        ,dest.SerialNumber              = src.SerialNumber
        ,dest.MbaReportNumber           = src.MbaReportNumber
        ,dest.Tolerance                 = src.Tolerance
        ,dest.NominalValue              = src.NominalValue
        ,dest.PairId                    = COALESCE(src.PairId, dest.PairId)
        /* MBA-895: the right-hand side reads the row as it was before this UPDATE */
        ,dest.MasterValueIsCompensated  = CASE
             WHEN src.MasterValue IS NULL THEN 0
             WHEN src.MasterValueIsCompensated IS NOT NULL THEN src.MasterValueIsCompensated
             /* kept only while the reading is the same reading of the same master: a value moved
                to another master, channel or unit was not compensated by that one (review of PR #99) */
             WHEN EXISTS (SELECT dest.MasterValue, dest.SensorMeasurementDeviceId, dest.ChannelNumber, dest.MasterValueUnitId
                          INTERSECT
                          SELECT src.MasterValue, src.SensorMeasurementDeviceId, src.ChannelNumber, src.MasterValueUnitId)
                  THEN dest.MasterValueIsCompensated
             ELSE 0 END
        ,dest.UpdatedDate               = GETDATE()
        ,dest.UpdateUserID              = @LoggedInUserId
    FROM [dbo].[MeasurmentPointsToOrderDetailsItems] dest
    JOIN #parsedData src
        ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
    WHERE dest.IsDeleted = 0
      AND src.MeasurmentPointsToOrderDetailsItemId IS NOT NULL;

    /* 2. INSERT new rows */
    INSERT INTO [dbo].[MeasurmentPointsToOrderDetailsItems] (
        OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName,
        MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber, UpdateUserID,
        MasterValue, MasterValueUnitId, AdditionalValue, AdditionalValueUnitId,
        StabilityValue, UncertancyValue, MeasuredValue, MeasuredValueUnitId,
        SerialNumber, MbaReportNumber, Tolerance, NominalValue, PairId,
        MasterValueIsCompensated,
        PointSource   /* MBA-1039 */
    )
    SELECT
        src.OrderDetailsItemId, src.SensorMeasurementDeviceId, src.MeasurmentPointName,
        src.MeasurmentPointCoordX, src.MeasurmentPointCoordY, src.ChannelNumber, @LoggedInUserId,
        src.MasterValue, src.MasterValueUnitId, src.AdditionalValue, src.AdditionalValueUnitId,
        src.StabilityValue, src.UncertancyValue, src.MeasuredValue, src.MeasuredValueUnitId,
        src.SerialNumber, src.MbaReportNumber, src.Tolerance, src.NominalValue, src.PairId,
        /* MBA-895 */
        CASE WHEN src.MasterValue IS NULL THEN 0 ELSE ISNULL(src.MasterValueIsCompensated, 0) END,
        2   /* MBA-1039: the sensors table */
    FROM #parsedData src
    LEFT JOIN [dbo].[MeasurmentPointsToOrderDetailsItems] dest
        ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
        AND dest.IsDeleted = 0
    WHERE dest.MeasurmentPointsToOrderDetailsItemId IS NULL
      AND src.OrderDetailsItemId IS NOT NULL
      AND src.ChannelNumber IS NOT NULL;

    /* 3. Write the device's own UUT serial back to OrderDetailsItems (and its MABA No, only when it has none).

       MBA-855: a device's table rows may carry another MABA No, and a different MABA No may have a
       different UUT serial. This step used to take MIN() over ALL rows, so one such row replaced the
       device's own MABA No and serial with the other device's. Measured on STAGE 2026-10-26 in a
       rolled-back transaction: item 4146 went from 2628023/11 / mynew567 to 2628023/10 / AAA-OTHER-SN.
       Now only rows that carry the device's MABA No, or none, count. The device's MABA No comes from
       Priority, so it is only filled from the rows when the device has none. */
    UPDATE odi
    SET odi.SerialNumber = COALESCE(pd.SerialNumber, odi.SerialNumber),
        odi.MbaReportNumber = COALESCE(NULLIF(LTRIM(RTRIM(odi.MbaReportNumber)), ''), pd.MbaReportNumber)
    FROM [dbo].[OrderDetailsItems] odi
    JOIN (
        SELECT src.OrderDetailsItemId,
               MIN(NULLIF(LTRIM(RTRIM(src.SerialNumber)), '')) AS SerialNumber,
               MIN(NULLIF(LTRIM(RTRIM(src.MbaReportNumber)), '')) AS MbaReportNumber
        FROM #parsedData src
        JOIN [dbo].[OrderDetailsItems] own ON own.OrderDetailsItemId = src.OrderDetailsItemId
        WHERE NULLIF(LTRIM(RTRIM(own.MbaReportNumber)), '') IS NULL
           OR NULLIF(LTRIM(RTRIM(src.MbaReportNumber)), '') IS NULL
           OR LTRIM(RTRIM(src.MbaReportNumber)) = LTRIM(RTRIM(own.MbaReportNumber))
        GROUP BY src.OrderDetailsItemId
    ) pd ON odi.OrderDetailsItemId = pd.OrderDetailsItemId;

END