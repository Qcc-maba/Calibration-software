/*
    dbo.fnDeviceForMabaId                                                               MBA-1019
    ---------------------------------------------------------------------------------------------
    The active device a MABA number means, and for an old number of a merged device, the quantity.

    MBA-1019 made each temperature/humidity device one record: 30-1000-1 (°C) and 30-1000-2 (%RH)
    became 30-1000 with a Temperature and a Humidity range (dbo.MeasurementDeviceRanges). MABA 2000
    (kyulan) still sends certificates as 30-1000-1 / 30-1000-2, and a station's settings may still
    name them, so every place that turns a number into a device asks here:
      1. the live range whose LegacyMabaID is that number, on an active device: that device and
         the range's quantity, ViaLegacyMabaID 1. No suffix is parsed, so an odd record (30-700-2
         was °C) maps to the quantity the migration gave it;
      2. otherwise an ACTIVE device with exactly that number: MeasurementId NULL, ViaLegacyMabaID 0.
         A device that was not merged (21-712-1, five separate probes) has no legacy range and
         always answers for itself.
    No row when neither exists.

    The old number wins (PR #83 review): an old number is retired (ticket criterion 8), so an
    active record that some writer creates with it anyway - past the 51071 check in
    Create/EditEquipmentRecord - must not capture the MABA 2000 certificates or a station's reads.

    There is no separate legacy-number table to keep in step: the old number is the range's own
    provenance. When MABA 2000 stops sending old numbers, step 2 simply never matches.
*/
CREATE OR ALTER FUNCTION dbo.fnDeviceForMabaId
(
    @MabaID NVARCHAR(50)
)
RETURNS TABLE
AS
RETURN
(
    SELECT TOP (1) x.MeasurementDevicesId, x.MeasurementId, x.ViaLegacyMabaID
    FROM (
        SELECT MeasurementDevicesId = md.ID, MeasurementId = CAST(NULL AS INT),
               ViaLegacyMabaID = CAST(0 AS BIT), Pri = 1
        FROM dbo.MeasurementDevices AS md
        WHERE md.MabaID = @MabaID AND md.IsDeleted = 0
        UNION ALL
        SELECT r.MeasurementDevicesId, r.MeasurementId, CAST(1 AS BIT), 0
        FROM dbo.MeasurementDeviceRanges AS r
        JOIN dbo.MeasurementDevices AS md ON md.ID = r.MeasurementDevicesId AND md.IsDeleted = 0
        WHERE r.LegacyMabaID = @MabaID AND r.IsDeleted = 0
    ) AS x
    ORDER BY x.Pri, x.MeasurementDevicesId
);
GO
