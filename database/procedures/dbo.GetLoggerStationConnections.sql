/*
    dbo.GetLoggerStationConnections                                                     MBA-1126
    ---------------------------------------------------------------------------------------------
    The connection chosen on one station PC, COM (USB cable) or IP (the network), for each logger whose
    setup was last saved on that station.

    The app's logger setup pre-selects it when a logger is picked. A logger that has both is plugged in
    by USB on one computer and reached over the network on another (Nofar, Jira MBA-1071 comment 39310,
    point 2), so the logger row's Connection cannot say which one this computer uses.

    A logger missing from the result was last set up on another station, or on none; the app then falls
    back to the logger row (MeasurementDevices.Connection). No @WorkstationName, no rows. Same shape and
    rule as dbo.GetLoggerStationComPorts (MBA-1122).
*/
CREATE OR ALTER PROCEDURE [dbo].[GetLoggerStationConnections]
@WorkstationName NVARCHAR(128)
AS
BEGIN
SET NOCOUNT ON;

SELECT ls.LoggerMeasurementDeviceId,
       ls.[Connection]
FROM dbo.LoggerLastStation AS ls
WHERE ls.WorkstationName = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')
ORDER BY ls.LoggerMeasurementDeviceId

END
GO
