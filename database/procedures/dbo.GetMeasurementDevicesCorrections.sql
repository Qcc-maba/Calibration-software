SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 30/03/2025
-- Description:	Return corrections for measurment devices(history abd latest one)
-- JiraLink:
-- =============================================
/*
    MBA-950: reads the generic correction tables, returns the SAME SHAPE as before.

    The station loads a master's certificate through this procedure (Hydra/VCT
    CalibrationRepository, @GetLatestVersionOnly = 1). It reads Value1 and Deviation of each row as
    a point and interpolates between them; it never sees the quantity. Keeping the columns and the
    meaning of each row means no station code change and no new installer.

    Each row is one SEGMENT between neighbouring points of a one-axis certificate, exactly what a
    range row of dbo.MeasurementDevicesCorrections was:
        Value1 = the lower point, Value2 = the upper point, Deviation = the deviation at Value1,
        Equation = that segment's line 'x * (slope)  + const'.
    A certificate of one point gives one row with Value2 = Value1. ID is the lower point's
    DeviceCorrectionPointId (it was the range row's ID; nothing reads it).

    Which certificate with @GetLatestVersionOnly = 1
    ------------------------------------------------
    Before, the device's newest version, with every quantity in it mixed into one list - the
    station then interpolated across a temperature and a humidity curve as if they were one. Now
    one certificate: the current one-axis certificate of the DEVICE'S OWN quantity
    (MeasurementDevices.MeasurementId); failing that, the newest one-axis certificate of any
    quantity (dbo.fnCurrentDeviceCorrectionSet with no quantity). That keeps a temperature/humidity
    logger merged into one device (MBA-1019) serving its temperature certificate even when its
    humidity certificate is newer. Two-axis (humidity points) certificates are not returned: the
    station has no way to read them as segments. A device whose own quantity is current as points
    therefore gets no rows (no fallback to an older or other curve).
    @GetLatestVersionOnly = 0: every live one-axis certificate, newest first.

    MBA-1060 (kept): the MabaID is resolved to ONE active device that has corrections, so a retired
    duplicate is never read. MBA-1019: resolved through dbo.fnDeviceForMabaId; a merged
    temperature/humidity logger keeps MeasurementId = °C, so asking for 30-1000 returns its
    temperature curve, and asking for an old number (30-1000-2) returns that number's quantity.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetMeasurementDevicesCorrections]
@MabaID NVARCHAR(50),
@GetLatestVersionOnly BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @MeasurementDevicesId INT, @OwnQuantity INT, @SetId INT;

    /* MBA-1019: the number goes through dbo.fnDeviceForMabaId. An old number of a merged device
       (a station still configured with 30-1000-2) gets that device and the old record's quantity,
       so it keeps receiving the curve it received before the merge. */
    SELECT TOP (1) @MeasurementDevicesId = md.[ID], @OwnQuantity = COALESCE(f.[MeasurementId], md.[MeasurementId])
    FROM dbo.fnDeviceForMabaId(@MabaID) AS f
    JOIN [dbo].[MeasurementDevices] AS md ON md.[ID] = f.[MeasurementDevicesId]
    WHERE EXISTS (SELECT 1 FROM [dbo].[DeviceCorrectionSets] AS s
                  WHERE s.[MeasurementDevicesId] = md.[ID] AND s.[IsDeleted] = 0 AND s.[CorrectionMethodId] = 1);

    /* The own quantity's current certificate decides. When it is two-axis (humidity points), the
       station gets NOTHING rather than the fallback: an older one-axis curve of that quantity, or
       another quantity's curve, would compensate its readings wrongly (PR #82 review). The
       fallback is only for a device whose own quantity is unknown or has no certificate at all. */
    DECLARE @OwnSetId INT, @OwnMethod INT;
    SELECT @OwnSetId = c.DeviceCorrectionSetId, @OwnMethod = c.CorrectionMethodId
    FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, @OwnQuantity) AS c
    WHERE @OwnQuantity IS NOT NULL;

    /* MBA-1019 (PR #83 review): a merged device, or an old number of one, has a KNOWN quantity per
       range, so it never falls back to another quantity's curve and its history is that quantity's
       only. Otherwise a station on 30-1000-2 whose humidity range is "Not calibrated" would
       compensate humidity with the temperature curve. */
    DECLARE @PerQuantity BIT =
        IIF(@OwnQuantity IS NOT NULL
            AND (EXISTS (SELECT 1 FROM dbo.fnDeviceForMabaId(@MabaID) WHERE ViaLegacyMabaID = 1)
                 OR EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                            WHERE r.MeasurementDevicesId = @MeasurementDevicesId AND r.IsDeleted = 0)), 1, 0);

    SET @SetId = CASE WHEN @OwnSetId IS NULL AND @PerQuantity = 1 THEN NULL
                      WHEN @OwnSetId IS NULL
                      THEN (SELECT c.DeviceCorrectionSetId FROM dbo.fnCurrentDeviceCorrectionSet(@MeasurementDevicesId, NULL) AS c)
                      WHEN @OwnMethod = 1 THEN @OwnSetId
                      ELSE NULL END;

    ;WITH Sets AS
    (
        SELECT s.DeviceCorrectionSetId, s.MeasurementDevicesId, s.MeasurementId, s.UnitID, s.CreatedDate,
               s.CorVersion, s.MainCategoryId, s.Note
        FROM dbo.DeviceCorrectionSets AS s
        WHERE s.MeasurementDevicesId = @MeasurementDevicesId
          AND s.IsDeleted = 0
          AND s.CorrectionMethodId = 1
          AND (@PerQuantity = 0 OR s.MeasurementId = @OwnQuantity)
          AND (@GetLatestVersionOnly = 0 OR s.DeviceCorrectionSetId = @SetId)
    ),
    Pts AS
    (
        SELECT p.DeviceCorrectionSetId, p.DeviceCorrectionPointId, p.Reference, p.Deviation,
               NextRef = LEAD(p.Reference) OVER (PARTITION BY p.DeviceCorrectionSetId ORDER BY p.Reference),
               NextDev = LEAD(p.Deviation) OVER (PARTITION BY p.DeviceCorrectionSetId ORDER BY p.Reference),
               N       = COUNT(*) OVER (PARTITION BY p.DeviceCorrectionSetId)
        FROM dbo.DeviceCorrectionPoints AS p
        WHERE p.DeviceCorrectionSetId IN (SELECT DeviceCorrectionSetId FROM Sets)
    )
    SELECT [ID]                   = p.DeviceCorrectionPointId,
           [Value1]               = p.Reference,
           [Value2]               = COALESCE(p.NextRef, p.Reference),
           [Deviation]            = p.Deviation,
           [Note]                 = s.Note,
           [MeasurementDevicesId] = s.MeasurementDevicesId,
           [MeasurementId]        = s.MeasurementId,
           [UnitID]               = s.UnitID,
           [CreatedDate]          = CAST(s.CreatedDate AS DATETIME),
           [CorVersion]           = s.CorVersion,
           [DepartmentId]         = s.MainCategoryId,
           [Equation]             = N'x * (' + FORMAT(CAST(l.Slope AS DECIMAL(38,12)), N'0.############', 'en-US') + N')  '
                                  + CASE WHEN l.Const < 0 THEN N'- ' ELSE N'+ ' END
                                  + FORMAT(CAST(ABS(l.Const) AS DECIMAL(38,12)), N'0.############', 'en-US')
    FROM Pts AS p
    JOIN Sets AS s ON s.DeviceCorrectionSetId = p.DeviceCorrectionSetId
    CROSS APPLY (SELECT Slope = CASE WHEN p.NextRef IS NULL THEN 0
                                     ELSE CAST(p.NextDev - p.Deviation AS FLOAT) / CAST(p.NextRef - p.Reference AS FLOAT) END) AS g
    CROSS APPLY (SELECT g.Slope, Const = CAST(p.Deviation AS FLOAT) - g.Slope * CAST(p.Reference AS FLOAT)) AS l
    /* every point starts a segment except the top one; a one-point certificate is its own row */
    WHERE p.NextRef IS NOT NULL OR p.N = 1
    ORDER BY s.CorVersion DESC, p.Reference;
END
GO
