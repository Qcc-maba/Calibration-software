/*
    dbo.GetLoggerStationComPorts                                                        MBA-1122
    ---------------------------------------------------------------------------------------------
    The COM port each serial logger was last saved on, on one station PC.

    The app's logger setup pre-fills the port when a logger is picked. It used to read the port from
    the logger's own row, which held whatever station saved it last. This returns this station's
    ports instead, for every logger whoever owns it now: a logger that comes back to a station after
    a colleague used it elsewhere should open on the port it had here.

    A logger missing from the result has no port saved on this station; the app then falls back to
    the logger row (decision 1, Jira MBA-1122 comment 39231). No @WorkstationName, no rows.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetLoggerStationComPorts]
@WorkstationName NVARCHAR(128)
AS
BEGIN
SET NOCOUNT ON;

SELECT sp.LoggerMeasurementDeviceId,
       sp.COMAddress
FROM dbo.LoggerStationComPort AS sp
WHERE sp.WorkstationName = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')
ORDER BY sp.LoggerMeasurementDeviceId

END
GO
