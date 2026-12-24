/*
    dbo.GetLogersConfiguredByCalibrator
    ---------------------------------------------------------------------------------------------
    Original author: Eduard Kudlaiev, 02/07/2025
    The loggers a calibrator has configured, for the logger-connection popup.

    2026-08-24 (MBA-902): the popup showed "0" under מס' נקודות for every logger, and the channel
    picker had nothing to size itself from. The reason was simply that this proc never returned the
    number - MeasurementDevices.ConnectionPoints holds it (21-142 = 21, 31-80 = 61) but no
    procedure exposed it. Channel count is a property of the LOGGER, not of the sensor, so it
    belongs here.

    Added, all straight off the logger's own row, no filter or row changes:
        MabaID, Model, Manufacturer   - identity, so the caller need not look it up separately
        ConnectionPoints              - how many channels this logger has
    Plus a deterministic ORDER BY: the list came back in whatever order the join produced, which
    made the dropdown reshuffle between calls.

    MabaID sorts on its two numeric segments rather than as text, so 21-9 comes before 21-86.
    The DISTINCT is kept in a derived table because ORDER BY cannot reference expressions that are
    not in a DISTINCT select list, and the sort keys are not worth returning to the caller.

    2026-08-25 (MBA-902): the popup showed every logger anyone had ever configured. This procedure
    resolved @LoggedInUserId and @SourceId at the top and then never used them, so a calibrator saw
    other people's work and could not find their own.

    It now returns the loggers THIS caller configured. Relations with no owner recorded are still
    returned: SensorToLoggerRelation.UpdateUserID was NULL on every row because the insert in
    dbo.AssignMeasurmentDevicesToCalibrator named only the two device ids and never the user. That
    is fixed on the write side as of the same date, so the unowned set is historical and shrinks;
    dropping it instead would have emptied the popup for everyone on the day of the change.

    Pass @OnlyMine = 0 to see every configured logger, which is what this did before.

    MBA-1122 (2026-12-22): @WorkstationName, the station PC asking (ComServer passes its
    Environment.MachineName; the app passes what ComServer reported to it). For a COM logger,
    CommunicationDetails is then the port saved on THAT station (dbo.LoggerStationComPort), else the
    logger row's value as before (decision 1, Jira 39231). PortSavedOnStation says which one it is,
    so ComServer can prefer a logger that was actually set up on this PC. Without @WorkstationName
    nothing changes. Rows and their order are unchanged either way: the join is one row at most.

    MBA-1126 (2026-12-24): with @WorkstationName, CommunicationProtocol is the connection chosen on THAT
    station when it is the station the logger was last set up on (dbo.LoggerLastStation.Connection), else
    the logger row's, as before. A logger that has both can be on USB on one computer and on the network on
    another, so ComServer opens the serial port only where USB was chosen. The COM port then comes from
    the station as above; for IP, CommunicationDetails is the logger's address. Columns, rows and order
    are unchanged: that join is one row at most too.
    Review of #168, two exceptions: this station's IP choice is ignored once a save off any station has
    written a COM port into the logger row's IP (the station then opens that port, as before); and a
    logger last set up by USB on ANOTHER station is still COM here when this station saved a port for it.
    dbo.GetLoggerStationConnections applies the same rules for the app.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetLogersConfiguredByCalibrator]
@LoggedInUserEmail NVARCHAR(100),
@OnlyMine BIT = 1,
@WorkstationName NVARCHAR(128) = NULL
AS
BEGIN
SET NOCOUNT ON;

DECLARE @LoggedInUserId INT 
DECLARE @SourceId TINYINT

SELECT 
 @LoggedInUserId  = d.UserId 
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

DECLARE @Workstation NVARCHAR(128) = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')

	SELECT
	       l.LoggerMeasurementDeviceId,
	       l.FlowRate,
	       l.Interval,
	       l.CommunicationProtocol,
	       l.CommunicationDetails,
	       l.MabaID,
	       l.Model,
	       l.Manufacturer,
	       l.ConnectionPoints,
	       l.CountAssignedLoggers,
	       l.PortSavedOnStation
	FROM (
		SELECT DISTINCT
		       ltc.ID as LoggerMeasurementDeviceId,
		       ltc.FlowRate,
			   ltc.Interval,
			   cn.Connection as CommunicationProtocol,   -- MBA-1126: this station's choice, else the logger row's
			   -- MBA-1122: a COM logger's port is this station's, when it saved one
			   IIF(sp.COMAddress IS NOT NULL, sp.COMAddress, ltc.IP) AS CommunicationDetails,
			   CAST(IIF(sp.COMAddress IS NOT NULL, 1, 0) AS BIT) AS PortSavedOnStation,
			   -- MBA-902: identity + channel count, which the popup had no way to get
			   ltc.MabaID,
			   ltc.Model,
			   ltc.Manufacturer,
			   ltc.ConnectionPoints,
			   SUM(1) OVER( PARTITION BY ltc.ID) as CountAssignedLoggers
		FROM dbo.MeasurementDevices as ltc
		JOIN dbo.MeasurementDevicesMainClasses as mc ON ltc.MainClassId = mc.Id
		JOIN dbo.SensorToLoggerRelation as srl ON ltc.ID = srl.LoggerMeasurementDeviceId AND srl.IsDeleted = 0
		LEFT JOIN dbo.LoggerLastStation as ls ON ls.LoggerMeasurementDeviceId = ltc.ID   -- one row per logger
		CROSS APPLY (SELECT CASE
		    -- this station's choice; but not IP once a save off any station has put a COM port in IP: the
		    -- station then opens that port, as before, instead of neither dialling nor opening (review of #168)
		    WHEN ls.WorkstationName = @Workstation
		         AND NOT (ls.[Connection] = N'IP' AND LTRIM(ltc.IP) LIKE N'COM[0-9]%') THEN ls.[Connection]
		    -- USB here, then USB on another station: this station still opens the port it saved (review of #168)
		    WHEN ls.WorkstationName <> @Workstation AND ls.[Connection] = N'COM'
		         AND EXISTS (SELECT 1 FROM dbo.LoggerStationComPort AS p
		                     WHERE p.LoggerMeasurementDeviceId = ltc.ID AND p.WorkstationName = @Workstation) THEN N'COM'
		    ELSE ltc.Connection END AS Connection) AS cn
		LEFT JOIN dbo.LoggerStationComPort as sp ON sp.LoggerMeasurementDeviceId = ltc.ID
		                                        AND sp.WorkstationName = @Workstation
		                                        AND UPPER(LTRIM(RTRIM(cn.Connection))) = N'COM'
		WHERE mc.NameEnglish = 'Data logger' AND ltc.IsDeleted = 0
		  -- MBA-902: this caller's own configurations, plus the ones that predate owner tracking
		  AND (@OnlyMine = 0
		       OR srl.UpdateUserID = @LoggedInUserId
		       OR srl.UpdateUserID IS NULL)
	) AS l
	ORDER BY
		 TRY_CAST(LEFT(l.MabaID, CHARINDEX('-', l.MabaID + '-') - 1) AS INT),
		 TRY_CAST(LEFT(STUFF(l.MabaID, 1, CHARINDEX('-', l.MabaID + '-'), ''),
		               CHARINDEX('/', STUFF(l.MabaID, 1, CHARINDEX('-', l.MabaID + '-'), '') + '/') - 1) AS INT),
		 l.MabaID

END
