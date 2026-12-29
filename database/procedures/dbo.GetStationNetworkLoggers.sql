/*
    dbo.GetStationNetworkLoggers                                                        MBA-1071
    ---------------------------------------------------------------------------------------------
    The network loggers a calibration station dials: data loggers with Connection 'IP' and an address
    in MeasurementDevices.IP, that were last set up on this station (dbo.LoggerLastStation) and are in
    use (at least one live sensor relation).

    Called by each station's ComServer (CalibratorLoggerSettingsFromDb) at startup, at sign-in and
    every RediscoverIntervalSeconds, with @WorkstationName = its Environment.MachineName. Who is
    signed in does not matter: a calibrator account can be on several stations at once, and shared
    computers sign in under one general account (Nofar, Jira MBA-1071 comment 39310). A DAQ-9600
    takes one client, so a logger must be dialled by exactly one station, and dbo.LoggerLastStation
    holds one station per logger.

    Read-only. Returns MabaID and IP (trimmed, "host:port"); the station parses the address and skips
    one that is not host:port, with a log line.

    MBA-1126 (2026-12-24): the connection is the one chosen on the station (dbo.LoggerLastStation.Connection),
    not MeasurementDevices.Connection: a logger that has both can be on USB on one computer and on the
    network on another, and a station dials it only when it chose the network. IP also holds COM ports on
    some legacy rows (written by COM saves before MBA-1126 stopped them), so a value that is a COM port is
    not an address and is not dialled.

    MBA-1129 (2026-12-29): Clean-LoggerConnectionData.sql cleared those COM ports, and no save writes one
    into IP, so the COM-port filter is gone. Anything in IP that is still not host:port is skipped by the
    station with a log line, as before.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetStationNetworkLoggers]
    @WorkstationName NVARCHAR(128)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Workstation NVARCHAR(128) = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'');

    SELECT md.MabaID, LTRIM(RTRIM(md.IP)) AS IP
    FROM dbo.LoggerLastStation AS ls
    JOIN dbo.MeasurementDevices AS md ON md.ID = ls.LoggerMeasurementDeviceId
    JOIN dbo.MeasurementDevicesMainClasses AS mc ON mc.Id = md.MainClassId AND mc.NameEnglish = 'Data logger'
    WHERE ls.WorkstationName = @Workstation
      AND md.IsDeleted = 0
      AND ls.[Connection] = N'IP'
      AND NULLIF(LTRIM(RTRIM(md.IP)), '') IS NOT NULL
      AND EXISTS (SELECT 1 FROM dbo.SensorToLoggerRelation AS srl
                  WHERE srl.LoggerMeasurementDeviceId = md.ID AND srl.IsDeleted = 0)
    ORDER BY md.MabaID;
END
GO
