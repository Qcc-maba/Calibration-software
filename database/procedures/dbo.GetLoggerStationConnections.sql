/*
    dbo.GetLoggerStationConnections                                                     MBA-1126
    ---------------------------------------------------------------------------------------------
    The connection chosen on one station PC, COM (USB cable) or IP (the network), for each logger whose
    setup was last saved on that station.

    The app's logger setup pre-selects it when a logger is picked. A logger that has both is plugged in
    by USB on one computer and reached over the network on another (Nofar, Jira MBA-1071 comment 39310,
    point 2), so the logger row's Connection cannot say which one this computer uses.

    Same rules as dbo.GetLogersConfiguredByCalibrator @WorkstationName (review of #168), so the dialog
    starts where ComServer is:
      - this station's choice, except IP when the logger row's IP holds a COM port (a legacy row; no COM
        save writes IP since MBA-1126). No row then: the app falls back to the logger row, and never
        offers LAN without an address;
      - COM for a logger last set up by USB on ANOTHER station, when this station saved a port for it.

    A logger missing from the result falls back, in the app, to the logger row (MeasurementDevices.Connection).
    No @WorkstationName, no rows. Same shape as dbo.GetLoggerStationComPorts (MBA-1122).
*/
CREATE OR ALTER PROCEDURE [dbo].[GetLoggerStationConnections]
@WorkstationName NVARCHAR(128)
AS
BEGIN
SET NOCOUNT ON;

DECLARE @Workstation NVARCHAR(128) = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')

SELECT ls.LoggerMeasurementDeviceId,
       cn.[Connection]
FROM dbo.LoggerLastStation AS ls
JOIN dbo.MeasurementDevices AS md ON md.ID = ls.LoggerMeasurementDeviceId
CROSS APPLY (SELECT CASE
    WHEN ls.WorkstationName = @Workstation
         AND NOT (ls.[Connection] = N'IP' AND LTRIM(md.IP) LIKE N'COM[0-9]%') THEN ls.[Connection]
    WHEN ls.WorkstationName <> @Workstation AND ls.[Connection] = N'COM'
         AND EXISTS (SELECT 1 FROM dbo.LoggerStationComPort AS p
                     WHERE p.LoggerMeasurementDeviceId = ls.LoggerMeasurementDeviceId
                       AND p.WorkstationName = @Workstation) THEN N'COM'
    END AS [Connection]) AS cn
WHERE @Workstation IS NOT NULL
  AND cn.[Connection] IS NOT NULL
ORDER BY ls.LoggerMeasurementDeviceId

END
GO
