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

    DECLARE @UserId INT = (SELECT ID FROM dbo.Users WHERE Email = @LoggedInUserEmail);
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

    DROP TABLE IF EXISTS #Pts;
    SELECT Seq = ROW_NUMBER() OVER (ORDER BY p.Reference),
           Ref = CAST(p.Reference AS DECIMAL(18,6)),
           Rdg = CAST(p.Reading AS DECIMAL(18,6)),
           Dev = CAST(p.Reading AS DECIMAL(18,6)) - CAST(p.Reference AS DECIMAL(18,6))
    INTO #Pts
    FROM OPENJSON(@Data)
    WITH (Reference DECIMAL(25,15) '$.Reference', Reading DECIMAL(25,15) '$.Reading') AS p;

    IF EXISTS (SELECT 1 FROM #Pts WHERE Ref IS NULL OR Rdg IS NULL)
        THROW 51000, 'Every point needs both Reference and Reading.', 1;
    IF (SELECT COUNT(*) FROM #Pts) < 2
        THROW 51000, 'At least two points are needed to form a range.', 1;
    IF (SELECT COUNT(DISTINCT Ref) FROM #Pts) <> (SELECT COUNT(*) FROM #Pts)
        THROW 51000, 'Two points share a reference value, so the range between them has no width.', 1;

    BEGIN TRANSACTION;

    /* the lock holds the version number until the insert, so two saves cannot both take it */
    DECLARE @DeviceTop INT =
        CASE WHEN @Apply = 1
             THEN (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets WITH (UPDLOCK, HOLDLOCK)
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0)
             ELSE (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0) END;

    /* the one-axis certificate of this quantity in use now */
    DECLARE @CurrentSet INT, @Current INT;
    SELECT @CurrentSet = c.DeviceCorrectionSetId, @Current = c.CorVersion
    FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @MeasurementId) AS c
    WHERE c.CorrectionMethodId = 1;

    /* unchanged = the same references with the same deviations, no more and no fewer */
    DECLARE @NoChange BIT =
        CASE WHEN @CurrentSet IS NOT NULL
              AND NOT EXISTS (SELECT Ref, Dev FROM #Pts
                              EXCEPT
                              SELECT Reference, Deviation FROM dbo.DeviceCorrectionPoints
                              WHERE DeviceCorrectionSetId = @CurrentSet)
              AND NOT EXISTS (SELECT Reference, Deviation FROM dbo.DeviceCorrectionPoints
                              WHERE DeviceCorrectionSetId = @CurrentSet
                              EXCEPT
                              SELECT Ref, Dev FROM #Pts)
             THEN 1 ELSE 0 END;

    DECLARE @Version INT = CASE WHEN @NoChange = 1 THEN @Current ELSE ISNULL(@DeviceTop, 0) + 1 END;
    DECLARE @Outcome NVARCHAR(10) = CASE WHEN @NoChange = 1 THEN N'NoChange'
                                         WHEN @Apply = 1    THEN N'Saved'
                                         ELSE N'WouldSave' END;

    IF @Apply = 1 AND @NoChange = 0
    BEGIN
        DECLARE @SetId TABLE (Id INT);
        INSERT dbo.DeviceCorrectionSets
              (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem,
               OrderDetailsItemId, UnitID, MainCategoryId, Note, UpdateUserID)
        OUTPUT inserted.DeviceCorrectionSetId INTO @SetId
        VALUES (@MeasurementDevicesId, @MeasurementId, 1, @Version, N'Calibration',
                @OrderDetailsItemId, @UnitID, @MainCategoryId,
                CASE WHEN @OrderDetailsItemId IS NULL THEN N'MBA-816 master calibration'
                     ELSE CONCAT(N'MBA-816 master calibration, OrderDetailsItemId ', @OrderDetailsItemId) END,
                @UserId);

        INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, Reference, Reading)
        SELECT s.Id, p.Ref, p.Rdg FROM #Pts AS p CROSS JOIN @SetId AS s;
    END;

    COMMIT TRANSACTION;

    /* the segments between neighbouring points, in the shape the result has always had */
    SELECT Outcome       = @Outcome,
           CorVersion    = @Version,
           Source        = N'new',
           MeasurementId = @MeasurementId,
           Value1        = a.Ref,
           Value2        = b.Ref,
           Deviation     = a.Dev,
           Equation      = N'x * (' + FORMAT(CAST(l.Slope AS DECIMAL(38,12)), N'0.############', 'en-US') + N')  '
                         + CASE WHEN l.Const < 0 THEN N'- ' ELSE N'+ ' END
                         + FORMAT(CAST(ABS(l.Const) AS DECIMAL(38,12)), N'0.############', 'en-US')
    FROM #Pts AS a
    JOIN #Pts AS b ON b.Seq = a.Seq + 1
    CROSS APPLY (SELECT Slope = CAST(b.Dev - a.Dev AS FLOAT) / CAST(b.Ref - a.Ref AS FLOAT)) AS s
    CROSS APPLY (SELECT s.Slope, Const = CAST(a.Dev AS FLOAT) - s.Slope * CAST(a.Ref AS FLOAT)) AS l
    ORDER BY a.Ref;
END;
GO
