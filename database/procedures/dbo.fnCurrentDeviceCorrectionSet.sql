/*
    dbo.fnCurrentDeviceCorrectionSet                                                     MBA-950
    ---------------------------------------------------------------------------------------------
    The certificate (dbo.DeviceCorrectionSets) that answers for a device and quantity now: the one
    with the highest CorVersion that is not deleted and has points. No row when there is none.

    @MeasurementId NULL means the caller does not know the quantity (temperature rows saved with
    no unit): then the newest ONE-AXIS certificate of any quantity, and when two quantities share
    that version the one with more points. That is the rule dbo.fnMasterValueAfterCorrection
    applied, and it could only ever see one-axis certificates.

    The single definition of "current". dbo.fnDeviceCorrection compensates with this set, and the
    read procedures' MasterHasCorrectionForQuantity asks whether it exists, so the two can never
    disagree about whether a master can compensate a row.
*/
CREATE OR ALTER FUNCTION dbo.fnCurrentDeviceCorrectionSet
(
    @MeasurementDevicesId INT,
    @MeasurementId        INT
)
RETURNS TABLE
AS
RETURN
(
    SELECT TOP (1) s.DeviceCorrectionSetId, s.MeasurementId, s.ConditionMeasurementId,
           s.CorrectionMethodId, s.CorVersion, PointCount = c.Points
    FROM dbo.DeviceCorrectionSets AS s
    CROSS APPLY (SELECT Points = COUNT(*) FROM dbo.DeviceCorrectionPoints AS p
                 WHERE p.DeviceCorrectionSetId = s.DeviceCorrectionSetId) AS c
    WHERE s.MeasurementDevicesId = @MeasurementDevicesId
      AND s.IsDeleted = 0
      AND (s.MeasurementId = @MeasurementId
           OR (@MeasurementId IS NULL AND s.CorrectionMethodId = 1))
      AND c.Points > 0
    ORDER BY s.CorVersion DESC, c.Points DESC, s.MeasurementId
);
GO
