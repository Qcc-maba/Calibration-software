-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.SaveMasterSensorCorrectionsBatch                                      MBA-816, MBA-950
    ---------------------------------------------------------------------------------------------
    A lab master that has been through the ordinary calibration workflow gets a new certificate
    when the calibrator presses "Save to DB" on the report screen, and only then. Not every
    calibration of a master should become its correction data, so nothing here runs on its own
    (Nofar, MBA-816, 08/09).

    MBA-950 schema change
    ---------------------
    Writes a one-axis certificate to the generic tables (dbo.DeviceCorrectionSets, method
    Interpolation1D, SourceSystem 'Calibration'; its points in dbo.DeviceCorrectionPoints) instead
    of ranges with equation texts in dbo.MeasurementDevicesCorrections. Parameters unchanged; the
    result keeps its columns.

    What that removed:
      * Points are stored as points: the reference value and what the master read. The old table
        could only hold N-1 ranges with an equation each, and lost the reading.
      * No more "carried forward" rows. The old function took the newest version of the whole
        device, so saving a temperature certificate hid the device's humidity one unless its rows
        were copied into the new version. Every quantity now has its own current certificate, so
        a save touches only its own quantity. The result no longer has 'carried forward' rows.

    Each point is its REFERENCE value and the master's reading there (Nofar, MBA-816, 24/09).
    Deviation = Reading - Reference is computed by the points table itself: the wizard already
    shows a column called Deviation that means something else (MasterValue - NominalValue), and the
    compensation subtracts this one, so a flipped sign would double every error.

    Versions
    --------
    Rows are never updated. Each save is a new certificate with CorVersion = the device's highest
    (any quantity) + 1, written in one transaction, so a half-written certificate can never become
    the current one. Saving the same points twice writes nothing: if they match the current
    certificate of this quantity (same references, same deviations to 1e-6), the outcome is
    NoChange.

    Parameters
    ----------
    @MabaID the master's MabaID - how the lab identifies it (Nofar, 24/09). Give this or
            @MeasurementDevicesId. A MabaID held by more than one live device is refused rather
            than guessed.
    @OrderDetailsItemId  the calibration this came from, kept on the certificate. When neither
            @MabaID nor @MeasurementDevicesId is given, the master is worked out from this item's
            serial number by dbo.fnMasterForOrderItem ('1-21-214' -> 21-214) - so the screen can
            pass the item it is on and nothing else. Only items of @CustomerCodes (default '1',
            QCC) are resolved: a lab master is a QCC device, and the rule matches the one the
            button is shown by (dbo.GetMasterForOrderItem).
    @MeasurementId  the quantity; NULL = the device's own MeasurementId.
    @Data   JSON array of points, e.g. [{"Reference":0.039,"Reading":0.04}, ...]. At least two,
            no repeated reference, no NULLs. Reading = what the master being calibrated showed.
            MBA-1019: a point may carry "MeasurementId", or "UnitId" (its row's unit, used only for
            a device with ranges). A merged temperature/humidity device is
            then saved in ONE call: one certificate per quantity that has points, in one
            transaction; every filled quantity needs two points, and on a device with ranges a
            quantity must be one of them. Its saved ranges take the order item's calibration and
            next-calibration dates, and the device's dates are re-derived from its ranges.
    @Apply  0 (default) returns what WOULD be written and touches nothing - the screen can show
            that before the calibrator confirms. 1 writes it.

    One result set, one row per segment between neighbouring points (as before, when they were
    stored as ranges): Outcome (WouldSave | Saved | NoChange), CorVersion, Source ('new'),
    MeasurementId, Value1, Value2, Deviation (at Value1), Equation ('x * (slope)  + const').

    Deliberately NOT restricted to QCC's devices. Showing the button for QCC only is the screen's
    rule for now, and saving for customer devices is expected later (Nofar, 24/09).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE dbo.SaveMasterSensorCorrectionsBatch
    @LoggedInUserEmail    NVARCHAR(255),
    @MeasurementDevicesId INT = NULL,   /* this, or @MabaID, or @OrderDetailsItemId alone */
    @Data                 NVARCHAR(MAX),
    @MeasurementId        INT = NULL,   /* NULL = the device's own MeasurementId */
    @UnitID               INT = NULL,
    @OrderDetailsItemId   INT = NULL,   /* the calibration this came from */
    @Apply                BIT = 0,
    @MabaID               NVARCHAR(50) = NULL,
    @CustomerCodes        NVARCHAR(200) = N'1'  /* customers whose items may be resolved to a lab master - QCC */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- MBA-1025: Users.Email is not unique - take one row, the active one first
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY IsActive DESC, ID);
    DECLARE @MainCategoryId INT;

    /* only the order item: the master is whatever its serial number names */
    IF @MeasurementDevicesId IS NULL AND NULLIF(LTRIM(RTRIM(@MabaID)), N'') IS NULL
       AND @OrderDetailsItemId IS NOT NULL
    BEGIN
        DECLARE @ItemMatches INT;
        SELECT @ItemMatches = COUNT(*), @MeasurementDevicesId = MIN(m.MeasurementDevicesId)
        FROM dbo.fnMasterForOrderItem(@OrderDetailsItemId, @CustomerCodes) AS m;

        IF @ItemMatches = 0
            THROW 51000, 'That order item is not a lab master: its serial number names no live master, or it is not a QCC item.', 1;
        IF @ItemMatches > 1
            THROW 51000, 'That order item''s serial number names more than one live device - pass MeasurementDevicesId.', 1;
    END;

    IF @MeasurementDevicesId IS NULL AND NULLIF(LTRIM(RTRIM(@MabaID)), N'') IS NOT NULL
    BEGIN
        /* MBA-1019: an old number of a merged device (30-1000-1) is retired and refused with the
           device it now belongs to, as everywhere a user names a device (51071). */
        IF EXISTS (SELECT 1 FROM dbo.fnDeviceForMabaId(LTRIM(RTRIM(@MabaID))) WHERE ViaLegacyMabaID = 1)
        BEGIN
            DECLARE @MergedInto NVARCHAR(50) = (SELECT TOP (1) md.MabaID FROM dbo.fnDeviceForMabaId(LTRIM(RTRIM(@MabaID))) AS f
                                                JOIN dbo.MeasurementDevices AS md ON md.ID = f.MeasurementDevicesId);
            DECLARE @RetiredMsg NVARCHAR(400) = CONCAT(N'MABA number ', LTRIM(RTRIM(@MabaID)),
                N' is a retired number: it is now a range of device ', @MergedInto, N'. Use ', @MergedInto, N'.');
            THROW 51071, @RetiredMsg, 1;
        END;

        DECLARE @Matches INT;
        SELECT @Matches = COUNT(*), @MeasurementDevicesId = MIN(md.ID)
        FROM dbo.MeasurementDevices AS md
        WHERE LTRIM(RTRIM(md.MabaID)) = LTRIM(RTRIM(@MabaID)) AND md.IsDeleted = 0;

        IF @Matches = 0
            THROW 51000, 'No live master carries that MabaID.', 1;
        IF @Matches > 1
            THROW 51000, 'That MabaID is held by more than one live device - pass MeasurementDevicesId.', 1;
    END;

    SELECT @MainCategoryId = md.MainCategoryId,
           @MeasurementId  = COALESCE(@MeasurementId, md.MeasurementId)
    FROM dbo.MeasurementDevices AS md
    WHERE md.ID = @MeasurementDevicesId AND md.IsDeleted = 0;

    IF @@ROWCOUNT = 0
        THROW 51000, 'Unknown or deleted master - give MeasurementDevicesId or MabaID.', 1;
    IF @MeasurementId IS NULL OR NOT EXISTS (SELECT 1 FROM dbo.Measurements WHERE ID = @MeasurementId)
        THROW 51000, 'MeasurementId is missing or unknown, and the device carries none.', 1;
    IF @UnitID IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceUnits WHERE MeasurementDeviceUnitId = @UnitID)
        THROW 51000, 'Unknown UnitID.', 1;
    IF ISJSON(@Data) = 0
        THROW 51000, 'Data is not valid JSON.', 1;

    /* MBA-1019: a point may name its quantity ("MeasurementId"), or the unit its row was measured
       in ("UnitId", dbo.MeasurementDeviceUnits - what a calibration row carries; mapped to the
       quantity of the same name, °C -> °C, %RH -> %RH). A merged temperature/humidity device is
       saved in ONE call: one certificate per quantity whose points were filled, all in one
       transaction (ticket criterion 5). The unit is used ONLY for a device with ranges, so an
       ordinary device's save never changes because of a row's unit. Points without either are the
       device's own quantity, as before. */
    DECLARE @HasRanges BIT = IIF(EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges
                                         WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0), 1, 0);
    /* a table variable, not #Pts: it stays writable when a caller's transaction is doomed, so a
       refusal below always reports its own reason */
    DECLARE @Pts TABLE (Qty INT, Ref DECIMAL(18,6), Rdg DECIMAL(18,6), Dev DECIMAL(18,6));
    INSERT @Pts (Qty, Ref, Rdg, Dev)
    SELECT Qty = COALESCE(p.MeasurementId,
                          CASE WHEN @HasRanges = 1 AND p.UnitId IS NOT NULL
                               THEN (SELECT TOP (1) m.ID
                                     FROM dbo.MeasurementDeviceUnits AS u
                                     JOIN dbo.Measurements AS m ON m.NameEn = u.ShortNameEn AND m.IsDeleted = 0
                                     WHERE u.MeasurementDeviceUnitId = p.UnitId
                                     ORDER BY m.ID) END,
                          @MeasurementId),
           Ref = CAST(p.Reference AS DECIMAL(18,6)),
           Rdg = CAST(p.Reading AS DECIMAL(18,6)),
           Dev = CAST(p.Reading AS DECIMAL(18,6)) - CAST(p.Reference AS DECIMAL(18,6))
    FROM OPENJSON(@Data)
    WITH (Reference DECIMAL(25,15) '$.Reference', Reading DECIMAL(25,15) '$.Reading',
          MeasurementId INT '$.MeasurementId', UnitId INT '$.UnitId') AS p;

    IF NOT EXISTS (SELECT 1 FROM @Pts)
        THROW 51000, 'No points: fill at least one range.', 1;
    IF EXISTS (SELECT 1 FROM @Pts WHERE Ref IS NULL OR Rdg IS NULL)
        THROW 51000, 'Every point needs both Reference and Reading.', 1;
    IF EXISTS (SELECT 1 FROM @Pts AS p WHERE NOT EXISTS (SELECT 1 FROM dbo.Measurements AS m WHERE m.ID = p.Qty))
        THROW 51000, 'A point names an unknown MeasurementId.', 1;
    /* PR #84 review: a UnitId that maps to no quantity must not fall through to the device's own
       quantity - a humidity row would land in the temperature certificate the station compensates with */
    IF @HasRanges = 1
       AND EXISTS (SELECT 1
                   FROM OPENJSON(@Data) WITH (MeasurementId INT '$.MeasurementId', UnitId INT '$.UnitId') AS p
                   WHERE p.MeasurementId IS NULL AND p.UnitId IS NOT NULL
                     AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceUnits AS u
                                     JOIN dbo.Measurements AS m ON m.NameEn = u.ShortNameEn AND m.IsDeleted = 0
                                     WHERE u.MeasurementDeviceUnitId = p.UnitId))
        THROW 51000, 'A point''s UnitId maps to no quantity.', 1;
    IF @HasRanges = 1
       AND EXISTS (SELECT 1 FROM @Pts AS p
                   WHERE NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                                     WHERE r.MeasurementDevicesId = @MeasurementDevicesId AND r.IsDeleted = 0
                                       AND r.MeasurementId = p.Qty))
        THROW 51000, 'A point names a quantity this device has no range for.', 1;
    IF EXISTS (SELECT 1 FROM @Pts GROUP BY Qty HAVING COUNT(*) < 2)
        THROW 51000, 'At least two points are needed to form a range (for every range that is filled).', 1;
    IF EXISTS (SELECT 1 FROM @Pts GROUP BY Qty, Ref HAVING COUNT(*) > 1)
        THROW 51000, 'Two points share a reference value, so the range between them has no width.', 1;

    DECLARE @Res TABLE (Qty INT PRIMARY KEY, Outcome NVARCHAR(10), Version INT);

    BEGIN TRANSACTION;

    /* the lock holds the version number until the insert, so two saves cannot both take it */
    DECLARE @DeviceTop INT =
        CASE WHEN @Apply = 1
             THEN (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets WITH (UPDLOCK, HOLDLOCK)
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0)
             ELSE (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0) END;
    DECLARE @NextVersion INT = ISNULL(@DeviceTop, 0) + 1;
    DECLARE @SetId TABLE (Id INT);

    DECLARE @Q INT, @CurrentSet INT, @Current INT, @NoChange BIT, @Version INT;
    DECLARE qty CURSOR LOCAL FAST_FORWARD FOR SELECT DISTINCT Qty FROM @Pts ORDER BY Qty;
    OPEN qty;
    FETCH NEXT FROM qty INTO @Q;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* the one-axis certificate of this quantity in use now */
        SELECT @CurrentSet = NULL, @Current = NULL;
        SELECT @CurrentSet = c.DeviceCorrectionSetId, @Current = c.CorVersion
        FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @Q) AS c
        WHERE c.CorrectionMethodId = 1;

        /* unchanged = the same references with the same deviations, no more and no fewer */
        SET @NoChange =
            CASE WHEN @CurrentSet IS NOT NULL
                  AND NOT EXISTS (SELECT Ref, Dev FROM @Pts WHERE Qty = @Q
                                  EXCEPT
                                  SELECT Reference, Deviation FROM dbo.DeviceCorrectionPoints
                                  WHERE DeviceCorrectionSetId = @CurrentSet)
                  AND NOT EXISTS (SELECT Reference, Deviation FROM dbo.DeviceCorrectionPoints
                                  WHERE DeviceCorrectionSetId = @CurrentSet
                                  EXCEPT
                                  SELECT Ref, Dev FROM @Pts WHERE Qty = @Q)
                 THEN 1 ELSE 0 END;

        SET @Version = CASE WHEN @NoChange = 1 THEN @Current ELSE @NextVersion END;
        IF @NoChange = 0 SET @NextVersion += 1;

        INSERT @Res VALUES (@Q, CASE WHEN @NoChange = 1 THEN N'NoChange'
                                     WHEN @Apply = 1    THEN N'Saved'
                                     ELSE N'WouldSave' END, @Version);

        IF @Apply = 1 AND @NoChange = 0
        BEGIN
            DELETE @SetId;
            INSERT dbo.DeviceCorrectionSets
                  (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem,
                   OrderDetailsItemId, UnitID, MainCategoryId, Note, UpdateUserID)
            OUTPUT inserted.DeviceCorrectionSetId INTO @SetId
            VALUES (@MeasurementDevicesId, @Q, 1, @Version, N'Calibration',
                    /* PR #84 review: each certificate of a merged device carries its own range's
                       unit; @UnitID only for a device without ranges */
                    @OrderDetailsItemId,
                    COALESCE((SELECT TOP (1) r.UnitId FROM dbo.MeasurementDeviceRanges AS r
                              WHERE r.MeasurementDevicesId = @MeasurementDevicesId AND r.MeasurementId = @Q
                                AND r.IsDeleted = 0), @UnitID),
                    @MainCategoryId,
                    CASE WHEN @OrderDetailsItemId IS NULL THEN N'MBA-816 master calibration'
                         ELSE CONCAT(N'MBA-816 master calibration, OrderDetailsItemId ', @OrderDetailsItemId) END,
                    @UserId);

            INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading)
            SELECT s.Id, p.Ref, p.Rdg FROM @Pts AS p CROSS JOIN @SetId AS s WHERE p.Qty = @Q;
        END;

        FETCH NEXT FROM qty INTO @Q;
    END;
    CLOSE qty; DEALLOCATE qty;

    /* MBA-1019: a merged device's saved ranges take this calibration's dates (the order item's
       ActualCalibrationDate / NextCalibrationDate; today when the item has none), and the device
       record is re-derived: latest calibration, furthest expiry (Nofar, 38566). A range that was
       not filled keeps its dates, or stays "Not calibrated".
       PR #84 review: only ranges that got a NEW certificate (Saved, not NoChange) are re-dated, and
       only forward, so re-pressing Save on an older order item cannot move dates back. The next
       calibration is this item's (NULL when it has none), never the previous cycle's: a range
       calibrated today must not show the old, possibly past, expiry.
       PR #84 review, round 2: when the item gives no next date (no item, or an item without one),
       the range keeps its own interval: the old CalibrationDate -> NextCalibration span, counted
       from the new date. With no interval either, the range's expiry stays unknown (NULL), and the
       device shows no expiry rather than the other range's, when that one is already past the
       latest calibration. */
    IF @Apply = 1
       AND EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0)
    BEGIN
        DECLARE @CalDate DATETIME2, @NextCal DATETIME2;
        SELECT @CalDate = i.ActualCalibrationDate, @NextCal = i.NextCalibrationDate
        FROM dbo.OrderDetailsItems AS i WHERE i.OrderDetailsItemId = @OrderDetailsItemId;
        SET @CalDate = COALESCE(@CalDate, CAST(dbo.fnIsraelToday() AS DATETIME2));  /* MBA-1020: the lab's day */

        UPDATE r SET CalibrationDate = @CalDate,
                     NextCalibration = COALESCE(@NextCal,
                                                CASE WHEN NOT r.NextCalibration > r.CalibrationDate THEN NULL
                                                     /* whole calendar months stay months, so a year stays a year across a leap day */
                                                     WHEN DATEADD(MONTH, DATEDIFF(MONTH, r.CalibrationDate, r.NextCalibration), r.CalibrationDate) = r.NextCalibration
                                                     THEN DATEADD(MONTH, DATEDIFF(MONTH, r.CalibrationDate, r.NextCalibration), @CalDate)
                                                     ELSE DATEADD(DAY, DATEDIFF(DAY, r.CalibrationDate, r.NextCalibration), @CalDate) END),
                     UpdateDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        FROM dbo.MeasurementDeviceRanges AS r
        WHERE r.MeasurementDevicesId = @MeasurementDevicesId AND r.IsDeleted = 0
          AND r.MeasurementId IN (SELECT Qty FROM @Res WHERE Outcome = N'Saved')
          AND (r.CalibrationDate IS NULL OR r.CalibrationDate <= @CalDate);

        UPDATE md SET CalibrationDate = d.LastCal,
                      NextCalibration = IIF(d.NextCal < d.LastCal
                                            AND EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r2
                                                        WHERE r2.MeasurementDevicesId = md.ID AND r2.IsDeleted = 0
                                                          AND r2.CalibrationDate = d.LastCal AND r2.NextCalibration IS NULL),
                                            NULL, d.NextCal),
                      UpdateDate = SYSUTCDATETIME()
        FROM dbo.MeasurementDevices AS md
        CROSS APPLY (SELECT LastCal = MAX(r.CalibrationDate), NextCal = MAX(r.NextCalibration)
                     FROM dbo.MeasurementDeviceRanges AS r
                     WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0) AS d
        WHERE md.ID = @MeasurementDevicesId;
    END;

    COMMIT TRANSACTION;

    /* the segments between neighbouring points of each quantity, in the shape the result has
       always had */
    ;WITH P AS (SELECT *, Seq = ROW_NUMBER() OVER (PARTITION BY Qty ORDER BY Ref) FROM @Pts)
    SELECT Outcome       = r.Outcome,
           CorVersion    = r.Version,
           Source        = N'new',
           MeasurementId = a.Qty,
           Value1        = a.Ref,
           Value2        = b.Ref,
           Deviation     = a.Dev,
           Equation      = N'x * (' + FORMAT(CAST(l.Slope AS DECIMAL(38,12)), N'0.############', 'en-US') + N')  '
                         + CASE WHEN l.Const < 0 THEN N'- ' ELSE N'+ ' END
                         + FORMAT(CAST(ABS(l.Const) AS DECIMAL(38,12)), N'0.############', 'en-US')
    FROM P AS a
    JOIN P AS b ON b.Qty = a.Qty AND b.Seq = a.Seq + 1
    JOIN @Res AS r ON r.Qty = a.Qty
    CROSS APPLY (SELECT Slope = CAST(b.Dev - a.Dev AS FLOAT) / CAST(b.Ref - a.Ref AS FLOAT)) AS s
    CROSS APPLY (SELECT s.Slope, Const = CAST(a.Dev AS FLOAT) - s.Slope * CAST(a.Ref AS FLOAT)) AS l
    ORDER BY a.Qty, a.Ref;
END;
GO
