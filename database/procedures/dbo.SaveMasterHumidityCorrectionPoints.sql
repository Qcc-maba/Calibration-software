/*
    dbo.SaveMasterHumidityCorrectionPoints                                               MBA-950
    ---------------------------------------------------------------------------------------------
    The data entry of a humidity master's certificate: points of (chamber temperature, reference
    humidity, what the master read). Written as a new two-axis certificate
    (dbo.DeviceCorrectionSets, method Interpolation2D, %RH over degrees C) with its points in
    dbo.DeviceCorrectionPoints; dbo.fnHumidityAfterCorrection interpolates over the newest one.

    Why points, and why three values each: humidity compensation depends on temperature and is
    found by interpolating over the triangle of points around the reading (Nofar, MBA-950,
    25.11.2026). A certificate that does not say the temperature of each point cannot feed that.
    A certificate taken at a single temperature is entered with that temperature on every point.

    MBA-950 schema change: written to the generic tables instead of
    dbo.MeasurementDevicesHumidityCorrections. Parameters and result are unchanged. The version is
    now numbered across the device (highest of any quantity + 1), as every certificate is; a
    certificate of another quantity is never touched or retired by this save.

    Deviation is not sent and not stored: the points table computes Reading - Reference itself.

    Parameters
    ----------
    @MabaID or @MeasurementDevicesId   the master. A MabaID held by more than one live device is
                                       refused rather than guessed.
    @Data   JSON array, e.g. [{"Temperature":23,"Reference":10.2,"Reading":10.6}, ...]. At least
            one point; no NULLs; reference humidity within 0..100; no two points at the same
            (temperature, reference).
    @Note   free text kept on the certificate (certificate number, lab, ...). Compared as given:
            saving the same points with a different note - or with none - writes a new version.
    @Apply  0 (default) returns what WOULD be written and touches nothing - the screen can show it
            before the calibrator confirms. 1 writes it.

    One result set, one row per point: Outcome (WouldSave | Saved | NoChange), CorVersion,
    Temperature, ReferenceHumidity, ReadingHumidity, Deviation. Saving the same points again writes
    nothing (NoChange), so a double click cannot create a second identical version.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE dbo.SaveMasterHumidityCorrectionPoints
    @LoggedInUserEmail    NVARCHAR(255),
    @Data                 NVARCHAR(MAX),
    @MeasurementDevicesId INT = NULL,
    @MabaID               NVARCHAR(50) = NULL,
    @Note                 NVARCHAR(500) = NULL,
    @Apply                BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- MBA-1025: Users.Email is not unique - take one row, the active one first
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY IsActive DESC, ID);
    /* a certificate saved under no one cannot be traced back to who entered it */
    IF @UserId IS NULL
        THROW 51000, 'No user has that e-mail address.', 1;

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

    IF NOT EXISTS (SELECT 1 FROM dbo.MeasurementDevices WHERE ID = @MeasurementDevicesId AND IsDeleted = 0)
        THROW 51000, 'Unknown or deleted master - give MeasurementDevicesId or MabaID.', 1;
    IF ISJSON(@Data) = 0
        THROW 51000, 'Data is not valid JSON.', 1;

    /* dbo.Measurements is numbered differently on the two servers: resolve by name */
    DECLARE @RhId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);
    DECLARE @TempId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);
    IF @RhId IS NULL OR @TempId IS NULL
        THROW 51000, 'Measurements has no percent RH or degree C row.', 1;

    DROP TABLE IF EXISTS #New;
    SELECT Temperature       = p.Temperature,
           ReferenceHumidity = p.Reference,
           ReadingHumidity   = p.Reading,
           Deviation         = p.Reading - p.Reference
    INTO #New
    FROM OPENJSON(@Data)
    WITH (Temperature DECIMAL(18,6) '$.Temperature',
          Reference   DECIMAL(18,6) '$.Reference',
          Reading     DECIMAL(18,6) '$.Reading') AS p;

    IF NOT EXISTS (SELECT 1 FROM #New)
        THROW 51000, 'At least one point is needed.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE Temperature IS NULL OR ReferenceHumidity IS NULL OR ReadingHumidity IS NULL)
        THROW 51000, 'Every point needs Temperature, Reference and Reading.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE ReferenceHumidity < 0 OR ReferenceHumidity > 100)
        /* no percent sign in the text: THROW then returns an empty message */
        THROW 51000, 'A reference humidity must be between 0 and 100 (percent RH).', 1;
    IF EXISTS (SELECT 1 FROM #New GROUP BY Temperature, ReferenceHumidity HAVING COUNT(*) > 1)
        THROW 51000, 'Two points share a temperature and a reference humidity.', 1;

    BEGIN TRANSACTION;

    /* the lock holds the version number until the insert, so two saves cannot both take it */
    DECLARE @DeviceTop INT =
        CASE WHEN @Apply = 1
             THEN (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets WITH (UPDLOCK, HOLDLOCK)
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0)
             ELSE (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets
                   WHERE MeasurementDevicesId = @MeasurementDevicesId AND IsDeleted = 0) END;

    /* the humidity points certificate in use now, if the current %RH certificate is one */
    DECLARE @CurrentSet INT, @Current INT;
    SELECT @CurrentSet = c.DeviceCorrectionSetId, @Current = c.CorVersion
    FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @RhId) AS c
    WHERE c.CorrectionMethodId = 2;

    /* unchanged = the same points exactly, no more and no fewer, and the same note. A corrected
       note alone (a fixed certificate number) is a change and writes a new version. */
    DECLARE @NoChange BIT =
        CASE WHEN @CurrentSet IS NOT NULL
              AND NOT EXISTS (SELECT Temperature, ReferenceHumidity, ReadingHumidity FROM #New
                              EXCEPT
                              SELECT ConditionValue, Reference, Reading
                              FROM dbo.DeviceCorrectionPoints WHERE DeviceCorrectionSetId = @CurrentSet)
              AND NOT EXISTS (SELECT ConditionValue, Reference, Reading
                              FROM dbo.DeviceCorrectionPoints WHERE DeviceCorrectionSetId = @CurrentSet
                              EXCEPT
                              SELECT Temperature, ReferenceHumidity, ReadingHumidity FROM #New)
              AND EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets
                          WHERE DeviceCorrectionSetId = @CurrentSet AND ISNULL(Note, N'') = ISNULL(@Note, N''))
             THEN 1 ELSE 0 END;

    DECLARE @Version INT = CASE WHEN @NoChange = 1 THEN @Current ELSE ISNULL(@DeviceTop, 0) + 1 END;
    DECLARE @Outcome NVARCHAR(10) = CASE WHEN @NoChange = 1 THEN N'NoChange'
                                         WHEN @Apply = 1    THEN N'Saved'
                                         ELSE N'WouldSave' END;

    IF @Apply = 1 AND @NoChange = 0
    BEGIN
        DECLARE @SetId TABLE (Id INT);
        INSERT dbo.DeviceCorrectionSets
              (MeasurementDevicesId, MeasurementId, ConditionMeasurementId, CorrectionMethodId, CorVersion,
               SourceSystem, Note, UpdateUserID)
        OUTPUT inserted.DeviceCorrectionSetId INTO @SetId
        VALUES (@MeasurementDevicesId, @RhId, @TempId, 2, @Version, N'Manual', @Note, @UserId);

        INSERT dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference, Reading)
        SELECT s.Id, n.Temperature, n.ReferenceHumidity, n.ReadingHumidity
        FROM #New AS n CROSS JOIN @SetId AS s;
    END;

    COMMIT TRANSACTION;

    SELECT Outcome = @Outcome, CorVersion = @Version,
           n.Temperature, n.ReferenceHumidity, n.ReadingHumidity, n.Deviation
    FROM #New AS n
    ORDER BY n.Temperature, n.ReferenceHumidity;
END;
GO
