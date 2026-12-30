/*
    dbo.GetLoggerStationConnections                                                     MBA-1126
    ---------------------------------------------------------------------------------------------
    The connection chosen on one station PC, COM (USB cable) or IP (the network), for each logger whose
    setup was last saved on that station.

    The app's logger setup pre-selects it when a logger is picked. A logger that has both is plugged in
    by USB on one computer and reached over the network on another (Nofar, Jira MBA-1071 comment 39310,
    point 2), so the logger row's Connection cannot say which one this computer uses.

    Same rule as dbo.GetLogersConfiguredByCalibrator @WorkstationName, so the dialog starts where
    ComServer is: this station's choice when it was the last to set the logger up.

    A logger missing from the result falls back, in the app, to the logger row (MeasurementDevices.Connection).
    No @WorkstationName, no rows.

    MBA-1129 (2026-12-29): the two exceptions of the review of #168 are gone with the saved COM port
    (dbo.LoggerStationComPort, dropped) and the legacy COM ports in MeasurementDevices.IP
    (Clean-LoggerConnectionData.sql).
*/
CREATE OR ALTER PROCEDURE [dbo].[GetLoggerStationConnections]
@WorkstationName NVARCHAR(128)
AS
BEGIN
SET NOCOUNT ON;

DECLARE @Workstation NVARCHAR(128) = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')

SELECT ls.LoggerMeasurementDeviceId,
       ls.[Connection]
FROM dbo.LoggerLastStation AS ls
WHERE @Workstation IS NOT NULL
  AND ls.WorkstationName = @Workstation
ORDER BY ls.LoggerMeasurementDeviceId

END
GO
