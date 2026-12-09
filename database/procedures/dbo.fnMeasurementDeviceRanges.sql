/*
    dbo.fnMeasurementDeviceRanges                                                       MBA-1019
    ---------------------------------------------------------------------------------------------
    Every measurement range of a device, one row each, whatever shape the device is stored in:
      - a merged device (dbo.MeasurementDeviceRanges has rows): those rows;
      - any other device: one row built from dbo.MeasurementDevices (WorkRangeMin/Max/UnitId,
        quantity MeasurementId, its dates), plus a second row from the MBA-902 second slot
        (WorkRangeMin2/Max2/UnitId2) when it is filled. That second row has no quantity of its own
        (the slot never stored one) and the device's dates.
    So readers (equipment screen, sensor pickers, certificate) handle one shape.

    IsCalibrated = 0 is "Not calibrated" (ticket criterion 4): the range has no calibration date.
    RangeSource says which shape the row came from: 'Range', 'Device', 'Device2'.

    MBA-843: DefaultDecimalPlaces / HighestDecimalPlaces, the range's supported resolution in
    decimal places (kyulan DefaultPrecision / HighestPrecision). The second-slot row shares the
    device's: it is the same kyulan record. Appended last so positional readers are not shifted.
*/
CREATE OR ALTER FUNCTION dbo.fnMeasurementDeviceRanges
(
    @MeasurementDevicesId INT
)
RETURNS TABLE
AS
RETURN
(
    SELECT r.MeasurementDevicesId, r.MeasurementId, r.RangeMin, r.RangeMax, r.UnitId, r.Resolution,
           r.AllowMinOutOfRange, r.AllowMaxOutOfRange, r.CalibrationDate, r.NextCalibration,
           IsCalibrated = CAST(IIF(r.CalibrationDate IS NULL, 0, 1) AS BIT),
           r.LegacyMabaID, RangeSource = N'Range',
           r.DefaultDecimalPlaces, r.HighestDecimalPlaces
    FROM dbo.MeasurementDeviceRanges AS r
    WHERE r.MeasurementDevicesId = @MeasurementDevicesId AND r.IsDeleted = 0

    UNION ALL

    SELECT md.ID, md.MeasurementId, md.WorkRangeMin, md.WorkRangeMax, md.WorkRangeUnitId,
           CAST(md.Resolution AS NUMERIC(18, 6)), md.AllowMinOutOfRange, md.AllowMaxOutOfRange,
           md.CalibrationDate, md.NextCalibration,
           CAST(IIF(md.CalibrationDate IS NULL, 0, 1) AS BIT), CAST(NULL AS NVARCHAR(50)), N'Device',
           md.DefaultDecimalPlaces, md.HighestDecimalPlaces
    FROM dbo.MeasurementDevices AS md
    WHERE md.ID = @MeasurementDevicesId
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                      WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0)

    UNION ALL

    SELECT md.ID, CAST(NULL AS INT), md.WorkRangeMin2, md.WorkRangeMax2, md.WorkRangeUnitId2,
           CAST(NULL AS NUMERIC(18, 6)), CAST(NULL AS BIT), CAST(NULL AS BIT),
           md.CalibrationDate, md.NextCalibration,
           CAST(IIF(md.CalibrationDate IS NULL, 0, 1) AS BIT), CAST(NULL AS NVARCHAR(50)), N'Device2',
           md.DefaultDecimalPlaces, md.HighestDecimalPlaces
    FROM dbo.MeasurementDevices AS md
    WHERE md.ID = @MeasurementDevicesId
      AND (md.WorkRangeMin2 IS NOT NULL OR md.WorkRangeMax2 IS NOT NULL)
      AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r
                      WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0)
);
GO
