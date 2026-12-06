/*
    dbo.GetMasterHumidityCorrectionPoints                                                MBA-950
    ---------------------------------------------------------------------------------------------
    The humidity certificate points of one master, for the data-entry screen: the newest version
    by default, or every version with @AllVersions = 1. Reads the two-axis %RH certificates in
    dbo.DeviceCorrectionSets / dbo.DeviceCorrectionPoints.

    Also says whether the master's humidity is compensated by a one-axis curve entered the old
    way, in MABA 2000 (HasLegacyHumidityCurve): 1 when its CURRENT %RH certificate is that curve.
    The newest points stay IsNewest = 1 so they can be edited; with HasLegacyHumidityCurve = 1 the
    screen says the curve, not those points, is what compensates (a curve newer than the points).

    MBA-950 schema change: same parameters and columns as before. CorVersion is now numbered across
    the device, so a master's first points certificate is usually not version 1.

    @MabaID or @MeasurementDevicesId. A MabaID held by more than one live device is refused.

    ONE result set - Prisma's $queryRaw reads only the first, and INSERT ... EXEC cannot take two:
    one row per point, each carrying the master's columns (MeasurementDevicesId, MabaID,
    NewestVersion, HasLegacyHumidityCurve). A master with no points yet returns a single row whose
    point columns (CorVersion ... UpdatedBy) are NULL.
*/
CREATE OR ALTER PROCEDURE dbo.GetMasterHumidityCorrectionPoints
    @MeasurementDevicesId INT = NULL,
    @MabaID               NVARCHAR(50) = NULL,
    @AllVersions          BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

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

    DECLARE @RhId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);

    DECLARE @Newest INT = (SELECT MAX(CorVersion) FROM dbo.DeviceCorrectionSets
                           WHERE MeasurementDevicesId = @MeasurementDevicesId AND MeasurementId = @RhId
                             AND CorrectionMethodId = 2 AND IsDeleted = 0);

    /* "the curve is in force": the CURRENT %RH certificate (the one dbo.fnHumidityAfterCorrection
       compensates with) is one-axis - no points yet, or a MABA 2000 curve arrived after the points.
       Not "any curve of any version" (PR #82 review). */
    DECLARE @HasCurve BIT = CASE WHEN EXISTS (
            SELECT 1 FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @RhId) AS c
            WHERE c.CorrectionMethodId = 1)
        THEN 1 ELSE 0 END;

    SELECT md.ID AS MeasurementDevicesId,
           MabaID = LTRIM(RTRIM(md.MabaID)),
           NewestVersion = @Newest,
           HasLegacyHumidityCurve = @HasCurve,
           pt.CorVersion,
           IsNewest = CAST(CASE WHEN pt.CorVersion IS NULL THEN NULL
                                WHEN pt.CorVersion = @Newest THEN 1 ELSE 0 END AS BIT),
           Temperature = pt.ConditionValue,
           ReferenceHumidity = pt.Reference,
           ReadingHumidity = pt.Reading,
           pt.Deviation,
           pt.Note, pt.CreatedDate,
           UpdatedBy = u.Email
    FROM dbo.MeasurementDevices AS md
    LEFT JOIN (SELECT s.MeasurementDevicesId, s.CorVersion, s.Note, s.CreatedDate, s.UpdateUserID,
                      p.ConditionValue, p.Reference, p.Reading, p.Deviation
               FROM dbo.DeviceCorrectionSets AS s
               JOIN dbo.DeviceCorrectionPoints AS p ON p.DeviceCorrectionSetId = s.DeviceCorrectionSetId
               WHERE s.MeasurementId = @RhId AND s.CorrectionMethodId = 2 AND s.IsDeleted = 0
                 AND (@AllVersions = 1 OR s.CorVersion = @Newest)) AS pt
           ON pt.MeasurementDevicesId = md.ID
    LEFT JOIN dbo.Users AS u ON u.ID = pt.UpdateUserID
    WHERE md.ID = @MeasurementDevicesId
    ORDER BY pt.CorVersion DESC, pt.ConditionValue, pt.Reference;
END;
GO
