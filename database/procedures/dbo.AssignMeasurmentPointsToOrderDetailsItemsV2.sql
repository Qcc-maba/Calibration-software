-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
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

    MBA-1094: rows typed on a calibration station are journaled there and may reach this procedure
    later, or twice. See database/schema/dbo.MeasurmentPointsToOrderDetailsItems.ClientRowId.sql.
    - ClientRowId (optional, per point): the id the page gave the row. Stored on INSERT. A point without
      a stored id whose ClientRowId the device already has updates that row instead of inserting a second.
    - "Delivery": true (per device object) marks the station's uploader sending a journaled state. Each
      point may then carry "Base": the row's values as the station last knew them in the database (null
      for a row the station created). Per point, the stored row decides (Ezequiel, MBA-1094):
        Inserted      no stored row: inserted
        NotSaved      no stored row, and one the INSERT below would skip (no channel / device): nothing
                      written - the station must not take it as delivered. A row of a Temperature/RH pair
                      without a channel is not NotSaved: the MBA-802 check refuses the save (51000)
        AlreadyThere  the stored row already holds these values: nothing written
        Updated       the stored row still holds Base (nobody else changed it), or Base is null, the
                      stored row carries the point's ClientRowId and still holds values the station itself
                      sent for it before ("Previous", from its journal): the station created the row and a
                      delivery's answer was lost, so it never learned the stored values. Compared by value,
                      not UpdatedDate, which any save of the device moves (review round 3): written
        Conflict      someone else changed the row since: the database keeps its values
        Gone          the row was deleted from the database: not written back
      Values are compared at the precision this procedure reads them with (the OPENJSON types below),
      not by UpdatedDate: the app re-sends every row of a device on each save, so UpdatedDate moves on
      rows nobody changed. The compared values include the effective MasterValueIsCompensated flag
      (as the MBA-1030 check below; a flag missing from Base, like one missing from the point, means
      the stored one). A delivery returns one result set: ClientRowId, PointId, Outcome per point. Two
      points of one save that would both be inserted with the same ClientRowId are refused (51000).
      A refusal (51000, 55001) still fails the whole call; the station's uploader treats it as final,
      tells the calibrator and moves on, so it never holds the station's session back.
    - The whole save runs in one transaction under an application lock per device, so a delivery and
      a save from the page cannot both insert the same ClientRowId.
*/
CREATE OR ALTER PROCEDURE [dbo].[AssignMeasurmentPointsToOrderDetailsItemsV2]
@LoggedInUserEmail NVARCHAR(255),
@Data NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @LoggedInUserId INT;
    SELECT @LoggedInUserId = ID FROM [dbo].[Users] WHERE Email = @LoggedInUserEmail;

    IF OBJECT_ID('tempdb..#parsedData') IS NOT NULL DROP TABLE #parsedData;

    SELECT
        IDENTITY(INT, 1, 1) AS RowNo, -- MBA-1094: which point of the payload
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
        c.MasterValueIsCompensated,
        /* MBA-1094 */
        TRY_CONVERT(UNIQUEIDENTIFIER, NULLIF(LTRIM(RTRIM(c.ClientRowId)), N'')) AS ClientRowId,
        ISNULL(d.Delivery, 0) AS Delivery,
        c.Base,
        c.Previous -- MBA-1094: values the station sent for this row before (a row it created, Base null)
    INTO #parsedData
    FROM OPENJSON(@Data)
    WITH (
        OrderDetailsItemId INT,
        Points NVARCHAR(MAX) AS JSON,
        Delivery BIT -- MBA-1094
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
        MasterValueIsCompensated BIT,
        /* MBA-1094 */
        ClientRowId NVARCHAR(50),
        Base NVARCHAR(MAX) AS JSON,
        Previous NVARCHAR(MAX) AS JSON
    ) AS c;

    /* MBA-1094: one save of a device at a time - a delivery and a save from the page must not both
       insert the same ClientRowId. Devices are locked in id order, so two saves cannot deadlock. */
    BEGIN TRAN;

    DECLARE @LockItem INT = (SELECT MIN(OrderDetailsItemId) FROM #parsedData);
    WHILE @LockItem IS NOT NULL
    BEGIN
        DECLARE @LockName NVARCHAR(255) = CONCAT(N'MeasurmentPointsToOrderDetailsItems:', @LockItem);
        DECLARE @LockResult INT;
        EXEC @LockResult = sys.sp_getapplock @Resource = @LockName, @LockMode = 'Exclusive',
                                             @LockOwner = 'Transaction', @LockTimeout = 30000;
        IF @LockResult < 0
            THROW 51094, 'Another save of this device is still running. Try again.', 1;
        SET @LockItem = (SELECT MIN(OrderDetailsItemId) FROM #parsedData WHERE OrderDetailsItemId > @LockItem);
    END;

    /* MBA-1094: a delivery always answers with its outcomes, even when it has none */
    DECLARE @IsDelivery BIT = CASE WHEN EXISTS (SELECT 1 FROM #parsedData WHERE Delivery = 1) THEN 1 ELSE 0 END;

    /* MBA-1094: one row, one ClientRowId - two new points with one id would both be inserted (review of #145).
       Points that name their stored row are left out: a save of the device must never be blocked by rows it
       already has (review round 2). */
    IF EXISTS (SELECT 1 FROM #parsedData AS p
               WHERE p.ClientRowId IS NOT NULL AND p.MeasurmentPointsToOrderDetailsItemId IS NULL
                 /* any stored row with that id, live or deleted: such a point is never inserted (review round 3) */
                 AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurmentPointsToOrderDetailsItems] AS known
                                 WHERE known.OrderDetailsItemId = p.OrderDetailsItemId
                                   AND known.ClientRowId = p.ClientRowId)
               GROUP BY p.OrderDetailsItemId, p.ClientRowId HAVING COUNT(*) > 1)
        THROW 51000, 'Two rows of one save share a ClientRowId.', 1;

    /* MBA-1094: a point without a stored id whose ClientRowId the device already has is that row. */
    UPDATE src
    SET src.MeasurmentPointsToOrderDetailsItemId = known.Id
    FROM #parsedData AS src
    CROSS APPLY (SELECT MIN(dest.MeasurmentPointsToOrderDetailsItemId) AS Id
                 FROM [dbo].[MeasurmentPointsToOrderDetailsItems] AS dest
                 WHERE dest.IsDeleted = 0
                   AND dest.OrderDetailsItemId = src.OrderDetailsItemId
                   AND dest.ClientRowId = src.ClientRowId) AS known
    WHERE src.MeasurmentPointsToOrderDetailsItemId IS NULL
      AND src.ClientRowId IS NOT NULL
      AND known.Id IS NOT NULL;

    /* MBA-1094: a delivery writes a point only where nobody else changed the row (see the header). */
    IF OBJECT_ID('tempdb..#outcome') IS NOT NULL DROP TABLE #outcome;
    CREATE TABLE #outcome (RowNo INT PRIMARY KEY, ClientRowId UNIQUEIDENTIFIER NULL, PointId INT NULL,
                           Outcome NVARCHAR(20) NOT NULL);

    INSERT INTO #outcome (RowNo, ClientRowId, PointId, Outcome)
    SELECT src.RowNo, src.ClientRowId, dest.MeasurmentPointsToOrderDetailsItemId,
        CASE
            WHEN dest.MeasurmentPointsToOrderDetailsItemId IS NULL
                 AND (src.MeasurmentPointsToOrderDetailsItemId IS NOT NULL
                      OR EXISTS (SELECT 1 FROM [dbo].[MeasurmentPointsToOrderDetailsItems] AS gone
                                 WHERE gone.IsDeleted = 1 AND gone.OrderDetailsItemId = src.OrderDetailsItemId
                                   AND gone.ClientRowId = src.ClientRowId))
                THEN N'Gone'
            /* the INSERT below skips these (review of #145) */
            WHEN dest.MeasurmentPointsToOrderDetailsItemId IS NULL
                 AND (src.ChannelNumber IS NULL OR src.OrderDetailsItemId IS NULL)
                 AND src.PairId IS NULL THEN N'NotSaved'
            WHEN dest.MeasurmentPointsToOrderDetailsItemId IS NULL THEN N'Inserted'
            WHEN EXISTS (SELECT dest.ChannelNumber, dest.SensorMeasurementDeviceId,
                                CAST(dest.MasterValue AS DECIMAL(18,6)), dest.MasterValueUnitId,
                                CAST(dest.AdditionalValue AS DECIMAL(10,4)), dest.AdditionalValueUnitId,
                                CAST(dest.StabilityValue AS DECIMAL(10,4)), CAST(dest.UncertancyValue AS DECIMAL(10,4)),
                                CAST(dest.MeasuredValue AS DECIMAL(10,4)), dest.MeasuredValueUnitId,
                                CAST(dest.SerialNumber AS NVARCHAR(100)), CAST(dest.MbaReportNumber AS NVARCHAR(100)),
                                CAST(dest.Tolerance AS DECIMAL(18,6)), CAST(dest.NominalValue AS DECIMAL(18,6)), dest.PairId,
                                CAST(ISNULL(dest.MasterValueIsCompensated, 0) AS BIT)
                         INTERSECT
                         SELECT src.ChannelNumber, src.SensorMeasurementDeviceId,
                                src.MasterValue, src.MasterValueUnitId,
                                src.AdditionalValue, src.AdditionalValueUnitId,
                                src.StabilityValue, src.UncertancyValue,
                                src.MeasuredValue, src.MeasuredValueUnitId,
                                src.SerialNumber, src.MbaReportNumber,
                                src.Tolerance, src.NominalValue, COALESCE(src.PairId, dest.PairId),
                                /* the flag the UPDATE below would store (MBA-895) */
                                CAST(CASE WHEN src.MasterValue IS NULL THEN 0 WHEN src.MasterValueIsCompensated IS NOT NULL THEN src.MasterValueIsCompensated ELSE ISNULL(dest.MasterValueIsCompensated, 0) END AS BIT))
                THEN N'AlreadyThere'
            /* the station's own row whose insert it never heard back about, still holding a value it sent
               (review of #145, rounds 2-3) */
            WHEN src.Base IS NULL AND src.ClientRowId IS NOT NULL AND dest.ClientRowId = src.ClientRowId
                 AND EXISTS (SELECT dest.ChannelNumber, dest.SensorMeasurementDeviceId,
                                    CAST(dest.MasterValue AS DECIMAL(18,6)), dest.MasterValueUnitId,
                                    CAST(dest.AdditionalValue AS DECIMAL(10,4)), dest.AdditionalValueUnitId,
                                    CAST(dest.StabilityValue AS DECIMAL(10,4)), CAST(dest.UncertancyValue AS DECIMAL(10,4)),
                                    CAST(dest.MeasuredValue AS DECIMAL(10,4)), dest.MeasuredValueUnitId,
                                    CAST(dest.SerialNumber AS NVARCHAR(100)), CAST(dest.MbaReportNumber AS NVARCHAR(100)),
                                    CAST(dest.Tolerance AS DECIMAL(18,6)), CAST(dest.NominalValue AS DECIMAL(18,6)), dest.PairId,
                                    CAST(ISNULL(dest.MasterValueIsCompensated, 0) AS BIT)
                             INTERSECT
                             SELECT pv.ChannelNumber, ISNULL(pv.SensorMeasurementDeviceId, 843),
                                    pv.MasterValue, pv.MasterValueUnitId,
                                    pv.AdditionalValue, pv.AdditionalValueUnitId,
                                    pv.StabilityValue, pv.UncertancyValue,
                                    pv.MeasuredValue, pv.MeasuredValueUnitId,
                                    pv.SerialNumber, pv.MbaReportNumber,
                                    pv.Tolerance, pv.NominalValue,
                                    COALESCE(TRY_CONVERT(UNIQUEIDENTIFIER, NULLIF(LTRIM(RTRIM(pv.PairId)), N'')), dest.PairId),
                                    CAST(CASE WHEN pv.MasterValue IS NULL THEN 0
                                              WHEN pv.MasterValueIsCompensated IS NOT NULL THEN pv.MasterValueIsCompensated
                                              ELSE ISNULL(dest.MasterValueIsCompensated, 0) END AS BIT)
                             FROM OPENJSON(src.Previous)
                             WITH (SensorMeasurementDeviceId INT, ChannelNumber INT,
                                   MasterValue DECIMAL(18,6), MasterValueUnitId INT,
                                   AdditionalValue DECIMAL(10,4), AdditionalValueUnitId INT,
                                   StabilityValue DECIMAL(10,4), UncertancyValue DECIMAL(10,4),
                                   MeasuredValue DECIMAL(10,4), MeasuredValueUnitId INT,
                                   SerialNumber NVARCHAR(100), MbaReportNumber NVARCHAR(100),
                                   Tolerance DECIMAL(18,6), NominalValue DECIMAL(18,6),
                                   PairId NVARCHAR(50), MasterValueIsCompensated BIT) AS pv)
                THEN N'Updated'
            WHEN src.Base IS NOT NULL
                 AND EXISTS (SELECT dest.ChannelNumber, dest.SensorMeasurementDeviceId,
                                    CAST(dest.MasterValue AS DECIMAL(18,6)), dest.MasterValueUnitId,
                                    CAST(dest.AdditionalValue AS DECIMAL(10,4)), dest.AdditionalValueUnitId,
                                    CAST(dest.StabilityValue AS DECIMAL(10,4)), CAST(dest.UncertancyValue AS DECIMAL(10,4)),
                                    CAST(dest.MeasuredValue AS DECIMAL(10,4)), dest.MeasuredValueUnitId,
                                    CAST(dest.SerialNumber AS NVARCHAR(100)), CAST(dest.MbaReportNumber AS NVARCHAR(100)),
                                    CAST(dest.Tolerance AS DECIMAL(18,6)), CAST(dest.NominalValue AS DECIMAL(18,6)), dest.PairId,
                                    CAST(ISNULL(dest.MasterValueIsCompensated, 0) AS BIT)
                             INTERSECT
                             SELECT b.ChannelNumber, ISNULL(b.SensorMeasurementDeviceId, 843),
                                    b.MasterValue, b.MasterValueUnitId,
                                    b.AdditionalValue, b.AdditionalValueUnitId,
                                    b.StabilityValue, b.UncertancyValue,
                                    b.MeasuredValue, b.MeasuredValueUnitId,
                                    b.SerialNumber, b.MbaReportNumber,
                                    b.Tolerance, b.NominalValue,
                                    COALESCE(TRY_CONVERT(UNIQUEIDENTIFIER, NULLIF(LTRIM(RTRIM(b.PairId)), N'')), dest.PairId),
                                    CAST(CASE WHEN b.MasterValue IS NULL THEN 0
                                              WHEN b.MasterValueIsCompensated IS NOT NULL THEN b.MasterValueIsCompensated
                                              ELSE ISNULL(dest.MasterValueIsCompensated, 0) END AS BIT)
                             FROM OPENJSON(src.Base)
                             WITH (SensorMeasurementDeviceId INT, ChannelNumber INT,
                                   MasterValue DECIMAL(18,6), MasterValueUnitId INT,
                                   AdditionalValue DECIMAL(10,4), AdditionalValueUnitId INT,
                                   StabilityValue DECIMAL(10,4), UncertancyValue DECIMAL(10,4),
                                   MeasuredValue DECIMAL(10,4), MeasuredValueUnitId INT,
                                   SerialNumber NVARCHAR(100), MbaReportNumber NVARCHAR(100),
                                   Tolerance DECIMAL(18,6), NominalValue DECIMAL(18,6),
                                   PairId NVARCHAR(50), MasterValueIsCompensated BIT) AS b)
                THEN N'Updated'
            ELSE N'Conflict'
        END
    FROM #parsedData AS src
    LEFT JOIN [dbo].[MeasurmentPointsToOrderDetailsItems] AS dest
        ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
       AND dest.OrderDetailsItemId = src.OrderDetailsItemId
       AND dest.IsDeleted = 0
    WHERE src.Delivery = 1
      /* a device sent with no points parses as one empty row */
      AND (src.ClientRowId IS NOT NULL OR src.MeasurmentPointsToOrderDetailsItemId IS NOT NULL OR src.ChannelNumber IS NOT NULL);

    DELETE src
    FROM #parsedData AS src
    JOIN #outcome AS o ON o.RowNo = src.RowNo
    WHERE o.Outcome IN (N'Gone', N'NotSaved', N'AlreadyThere', N'Conflict');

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
        ,dest.UpdatedDate               = SYSUTCDATETIME()
        ,dest.UpdateUserID              = @LoggedInUserId
    FROM [dbo].[MeasurmentPointsToOrderDetailsItems] dest
    JOIN #parsedData src
        ON dest.MeasurmentPointsToOrderDetailsItemId = src.MeasurmentPointsToOrderDetailsItemId
       /* review of #145: a point id of another device never rewrites that device's row */
       AND dest.OrderDetailsItemId = src.OrderDetailsItemId
    WHERE dest.IsDeleted = 0
      AND src.MeasurmentPointsToOrderDetailsItemId IS NOT NULL;

    /* 2. INSERT new rows */
    INSERT INTO [dbo].[MeasurmentPointsToOrderDetailsItems] (
        OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName,
        MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber, UpdateUserID,
        MasterValue, MasterValueUnitId, AdditionalValue, AdditionalValueUnitId,
        StabilityValue, UncertancyValue, MeasuredValue, MeasuredValueUnitId,
        SerialNumber, MbaReportNumber, Tolerance, NominalValue, PairId,
        MasterValueIsCompensated, ClientRowId,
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
        /* MBA-1094 */
        src.ClientRowId,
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

    /* MBA-1094: the id each inserted point got */
    UPDATE o
    SET o.PointId = ins.Id
    FROM #outcome AS o
    JOIN #parsedData AS src ON src.RowNo = o.RowNo
    CROSS APPLY (SELECT MIN(dest.MeasurmentPointsToOrderDetailsItemId) AS Id
                 FROM [dbo].[MeasurmentPointsToOrderDetailsItems] AS dest
                 WHERE dest.IsDeleted = 0
                   AND dest.OrderDetailsItemId = src.OrderDetailsItemId
                   AND dest.ClientRowId = src.ClientRowId) AS ins
    WHERE o.Outcome = N'Inserted' AND src.ClientRowId IS NOT NULL;

    COMMIT;

    IF @IsDelivery = 1
        SELECT ClientRowId, PointId, Outcome FROM #outcome ORDER BY RowNo;

END