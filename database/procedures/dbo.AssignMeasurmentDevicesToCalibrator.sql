-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.AssignMeasurmentDevicesToCalibrator
    ---------------------------------------------------------------------------------------------
    Original author: Eduard Kudlaiev, 02/07/2025
    Assigns a logger + sensor + channel combination to a calibrator.

    MBA-902 (2026-08-24): pressing refresh in the logger popup wiped the sensor's channel
    assignments. Two defects, both in how @ChannelNumbers was turned into #Channels.

      1. STRING_SPLIT('', ',') returns ONE row holding an empty string, and CAST('' AS INT) is 0.
         An empty parameter therefore inserted a phantom assignment to channel 0. Five such rows
         were found on STAGE.

      2. The final UPDATE marks every already-assigned channel that is not in #Channels as deleted.
         That is right when the calibrator genuinely removed a channel, but an empty list made it
         delete all of them at once - 11 rows in the same second on 2026-07-15.

    Fixed by ignoring blank and non-numeric entries when building #Channels, and by treating an
    empty list as "I have nothing to say about the channels" rather than "remove them all".
    Deliberate removal has its own procedure, DeleteCalibratorSensorChannelAssignment.

    MBA-1056 (2026-11-25): saving a sensor+logger pair that another calibrator already owned kept it
    theirs. The take-over UPDATE ran only WHERE UpdateUserID IS NULL, and
    dbo.GetLogersConfiguredByCalibrator shows a calibrator only their own and unowned relations - so
    the logger vanished from page 2 of the user who had just configured it, and the save said 200.
    Found on STAGE with 21-337 / 21-675 (devices 625 / 801), owned by user 14, saved by 2063.

    Decision (MBA-1056): a logger has one owner and the last save wins. One person uses a logger at
    a time, and its settings are stored once, on its MeasurementDevices row, which this procedure
    already overwrote on every save. So the save now takes the WHOLE logger: every live relation
    of it, not only this sensor's, so the previous owner's station stops picking up a COM port that
    was just changed under it. Each previous owner gets a dbo.LoggerOwnershipTransfer row, which
    page 2 shows them; the saver's own open rows for this logger are closed, since they have it back.

    Also: errors now reach the caller. The CATCH used to SELECT ERROR_MESSAGE() and roll back, which
    the app ignored, so a failed save reported success. And an e-mail that resolves to no user is
    refused instead of saving a relation that belongs to nobody (and so shows to everybody).

    MBA-843 (2026-12-06): @DecimalPlaces, the resolution the calibrator chose for this sensor in the
    logger dialog (display only - readings are saved unrounded). Stored on the live relation. NULL
    leaves the saved choice as it is, so callers that do not send it change nothing. Refused with
    51004 when it is above the sensor's HighestDecimalPlaces (kyulan HighestPrecision), when known.

    MBA-1122 (2026-12-22): a COM port belongs to the station PC the logger is plugged into, not to the
    logger. Stored once on MeasurementDevices.IP, the last station's port was pre-filled on the next
    station and opened by its ComServer. @WorkstationName is the station the app runs on (reported
    by its ComServer). With it, a COM save goes to dbo.LoggerStationComPort for that station and the
    logger row's IP is left alone. That row stays the fallback for stations that never saved one
    (decision 1, Jira 39231). Without it (a page not on a station, an older installer) the save is
    exactly what it was (decision 2). Network loggers are unchanged: an address is the logger's own.
    A station save with something that is not COM1..COM299 is refused with 51005, rather than
    written to the shared row.

    MBA-1019 (2026-12-23, PR #161 review): a merged temperature/humidity logger (30-1161: a data
    logger with ranges in dbo.MeasurementDeviceRanges) is accepted as the sensor too. Before the
    merge its -1 / -2 records were sensors; the sensor list offers it again, and without this the
    save refused it with 51000. A data logger without ranges is still refused.

    MBA-1071 (2026-12-24): a station dials the network loggers that were last set up on it, not those
    of the calibrator signed in: one calibrator account is often on several stations at once (Nofar,
    Jira 39310). A network ('IP') save made on a named station records that station in
    dbo.LoggerLastStation, one row per logger; any other save on a named station clears the row (review of
    #166). A save with no station name leaves it as it was. Read by dbo.GetStationNetworkLoggers.

    MBA-1126 (2026-12-24): USB or network per computer, for a logger that has both (Nofar, Jira MBA-1071
    comment 39310, point 2). MeasurementDevices.Connection was overwritten by every save, so choosing USB
    on one computer made the logger a USB logger everywhere and no station dialled it. A COM or IP save on
    a named station now records the choice in dbo.LoggerLastStation.Connection with the station (a USB
    save keeps the row as COM where #166 deleted it) and leaves MeasurementDevices.Connection alone: that
    stays the default for the other stations and for a page that is not on a station. The logger row's IP
    is the logger's network address and is written only by an IP save. A station save with any other
    protocol, and any save with no station name, are what they were. Review of #168: only a COM or IP
    default is left alone; any other value (imported 'RS-232', 'USB + LAN', NULL) takes the station's
    choice, because ComServer reads the baud rate from the digits in Connection.
    MBA-1126, replacing MBA-1122 decision 2 for COM (Jira MBA-1126): a COM save with no station name no
    longer writes its port into IP either, so no COM save ever overwrites a network address. Its port is
    not kept anywhere (VCT finds serial ports itself; whether the port is needed at all is a follow-up
    ticket). Ports already in IP (legacy rows) are still read as the fallback.
*/
CREATE OR ALTER PROCEDURE [dbo].[AssignMeasurmentDevicesToCalibrator]
@LoggedInUserEmail NVARCHAR(100),
@LoggerMeasurementDeviceId INT,
@FlowRate NVARCHAR(20),
@Interval INT,
@CommunicationProtocol NVARCHAR(100),
@CommunicationDetails NVARCHAR(100),
@SensorMeasurementDeviceId INT,
@UnitId INT NULL,
@WorkRangeUnitId INT NULL,
@ChannelNumbers NVARCHAR(MAX),
@DecimalPlaces TINYINT = NULL,
@WorkstationName NVARCHAR(128) = NULL

AS
BEGIN
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @LoggedInUserId INT
DECLARE @SourceId TINYINT

SELECT
 @LoggedInUserId  = d.UserId
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

/* MBA-1056: a NULL owner is "nobody's", which every calibrator sees. */
IF @LoggedInUserId IS NULL
THROW 51002, 'Incorrect @LoggedInUserEmail passed. No such user.', 1;

if NOT EXISTS (
SELECT 1 FROM dbo.MeasurementDevices as md
JOIN dbo.MeasurementDevicesMainClasses as mc ON md.MainClassId = mc.Id
WHERE mc.NameEnglish = 'Data logger' AND md.ID = @LoggerMeasurementDeviceId AND md.IsDeleted = 0
)
THROW 51000, 'Incorrect @LoggerMeasurementDeviceId passed. Device is not data logger or inactive.', 1;

if NOT EXISTS (
SELECT 1 FROM dbo.MeasurementDevices as md
JOIN dbo.MeasurementDevicesMainClasses as mc ON md.MainClassId = mc.Id
WHERE md.ID = @SensorMeasurementDeviceId AND md.IsDeleted = 0
  AND (mc.NameEnglish = 'Sensor'
       /* MBA-1019: a merged temperature/humidity logger, see the header */
       OR (mc.NameEnglish = 'Data logger'
           AND EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS r WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0)))
)
THROW 51000, 'Incorrect @SensorMeasurementDeviceId passed. Device is not sensor or inactive.', 1;

/* MBA-843: never more decimal places than the sensor supports. */
IF @DecimalPlaces IS NOT NULL
   AND (@DecimalPlaces > 9
        OR EXISTS (SELECT 1 FROM dbo.MeasurementDevices
                   WHERE ID = @SensorMeasurementDeviceId
                     AND HighestDecimalPlaces IS NOT NULL
                     AND @DecimalPlaces > HighestDecimalPlaces))
THROW 51004, 'Incorrect @DecimalPlaces passed. It is above the sensor''s highest resolution.', 1;

/* MBA-1122: a COM save made on a named station keeps its port per station. */
DECLARE @Workstation NVARCHAR(128) = NULLIF(LTRIM(RTRIM(@WorkstationName)), N'')
DECLARE @ComPort NVARCHAR(100) = UPPER(LTRIM(RTRIM(@CommunicationDetails)))
DECLARE @IsStationComSave BIT =
    IIF(@Workstation IS NOT NULL AND UPPER(LTRIM(RTRIM(@CommunicationProtocol))) = N'COM', 1, 0)
/* MBA-1126: the connection a named station chose, COM or IP; NULL for any other save */
DECLARE @StationConnection NVARCHAR(10) =
    IIF(@Workstation IS NOT NULL AND UPPER(LTRIM(RTRIM(@CommunicationProtocol))) IN (N'COM', N'IP'),
        UPPER(LTRIM(RTRIM(@CommunicationProtocol))), NULL)

IF @IsStationComSave = 1
   AND (@ComPort IS NULL   /* review of #159: NOT (NULL LIKE ...) is unknown, not true */
        OR NOT (@ComPort LIKE N'COM[1-9]' OR @ComPort LIKE N'COM[1-9][0-9]' OR @ComPort LIKE N'COM[1-2][0-9][0-9]'))
THROW 51005, 'Incorrect @CommunicationDetails passed. A COM logger saved on a station needs a port COM1..COM299.', 1;

DROP TABLE IF EXISTS #Channels

CREATE TABLE #Channels
(
ChannelNumber INT
)

/* MBA-902: blanks and stray separators must not become channel 0. */
INSERT #Channels(ChannelNumber)
SELECT DISTINCT CAST(LTRIM(RTRIM(value)) AS INT)
FROM STRING_SPLIT(@ChannelNumbers,',')
WHERE LTRIM(RTRIM(value)) <> ''
      AND LTRIM(RTRIM(value)) NOT LIKE '%[^0-9]%'

DECLARE @HasChannels BIT = IIF(EXISTS (SELECT 1 FROM #Channels), 1, 0)

BEGIN TRY
	
	BEGIN TRAN

	UPDATE [dbo].[MeasurementDevices]
	SET FlowRate = @FlowRate,
		Interval = @Interval,
		/* MBA-1126: a station's choice is the station's; it goes to LoggerLastStation below. A COM or IP default
		   is kept; anything else (imported text such as 'RS-232', which ComServer reads as 232 baud, or NULL)
		   takes the station's choice, as every save did before. Review of #168. */
		Connection = CASE WHEN @StationConnection IS NULL THEN @CommunicationProtocol
		                  WHEN UPPER(LTRIM(RTRIM(Connection))) IN (N'COM', N'IP') THEN Connection
		                  ELSE @StationConnection END,
		/* MBA-1122: a station's COM port is not the logger's; it goes to LoggerStationComPort below.
		   MBA-1126: nor is any other COM save's - IP holds the logger's network address, and a USB save made off
		   any station wiped it (only Set-NetworkLoggerIPs.sql brought it back). A COM save never writes IP. */
		IP = IIF(UPPER(LTRIM(RTRIM(@CommunicationProtocol))) = N'COM', IP, @CommunicationDetails),
		UpdateDate = SYSUTCDATETIME(),
		UpdateUserID = @LoggedInUserId
	WHERE ID = @LoggerMeasurementDeviceId

	IF @IsStationComSave = 1
	BEGIN
		UPDATE [dbo].[LoggerStationComPort]
		SET COMAddress = @ComPort, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @LoggedInUserId
		WHERE LoggerMeasurementDeviceId = @LoggerMeasurementDeviceId
		  AND WorkstationName = @Workstation
		  AND COMAddress <> @ComPort

		/* serialised by the logger-row UPDATE above, which every save of this logger takes first */
		INSERT [dbo].[LoggerStationComPort]([LoggerMeasurementDeviceId],[WorkstationName],[COMAddress],[UpdateUserID])
		SELECT @LoggerMeasurementDeviceId, @Workstation, @ComPort, @LoggedInUserId
		WHERE NOT EXISTS (SELECT 1 FROM [dbo].[LoggerStationComPort]
		                  WHERE LoggerMeasurementDeviceId = @LoggerMeasurementDeviceId
		                    AND WorkstationName = @Workstation)
	END

	/* MBA-1071: the station a logger was last set up on; only an IP row is dialled (GetStationNetworkLoggers).
	   MBA-1126: a COM or IP save on a station records the station AND its choice, so a USB save keeps the row as
	   COM and the station still dials nothing. A station save with any other protocol clears it. A save with no
	   station name leaves it, so a network save made off any station does not make an old station dial it. */
	IF @Workstation IS NOT NULL AND @StationConnection IS NULL
		DELETE [dbo].[LoggerLastStation] WHERE LoggerMeasurementDeviceId = @LoggerMeasurementDeviceId

	IF @StationConnection IS NOT NULL
	BEGIN
		UPDATE [dbo].[LoggerLastStation]
		SET WorkstationName = @Workstation, [Connection] = @StationConnection,
		    UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @LoggedInUserId
		WHERE LoggerMeasurementDeviceId = @LoggerMeasurementDeviceId
		  AND (WorkstationName <> @Workstation
		       OR [Connection] <> @StationConnection)

		/* serialised by the logger-row UPDATE above, which every save of this logger takes first */
		INSERT [dbo].[LoggerLastStation]([LoggerMeasurementDeviceId],[WorkstationName],[Connection],[UpdateUserID])
		SELECT @LoggerMeasurementDeviceId, @Workstation, @StationConnection, @LoggedInUserId
		WHERE NOT EXISTS (SELECT 1 FROM [dbo].[LoggerLastStation]
		                  WHERE LoggerMeasurementDeviceId = @LoggerMeasurementDeviceId)
	END

	/* MBA-902: record WHO configured this. The insert named only the two device ids, so
	   UpdateUserID stayed NULL on every relation ever created - which is why the logger popup
	   could not tell one calibrator's configuration from another's and showed everybody
	   everything. */
	INSERT [dbo].[SensorToLoggerRelation](
	[SensorMeasurementDeviceId],
	[LoggerMeasurementDeviceId],
	[UpdateUserID])
	SELECT @SensorMeasurementDeviceId ,@LoggerMeasurementDeviceId ,@LoggedInUserId
	WHERE NOT EXISTS (SELECT 1 FROM [dbo].[SensorToLoggerRelation] 
					  WHERE [SensorMeasurementDeviceId] = @SensorMeasurementDeviceId
	                  AND [LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
					  AND [IsDeleted] = 0)

	/* MBA-1056: the last save takes the whole logger. First tell each previous owner... */
	INSERT [dbo].[LoggerOwnershipTransfer]([LoggerMeasurementDeviceId],[FromUserId],[ToUserId])
	SELECT DISTINCT @LoggerMeasurementDeviceId, srl.UpdateUserID, @LoggedInUserId
	FROM [dbo].[SensorToLoggerRelation] AS srl
	/* PR #72 review: an owner id with no Users row would fail the FK and with it the whole save,
	   leaving the logger unsaveable. There is nobody to tell then, so no row. */
	JOIN [dbo].[Users] AS u ON u.ID = srl.UpdateUserID
	WHERE srl.[LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
	  AND srl.[IsDeleted] = 0
	  AND srl.UpdateUserID IS NOT NULL
	  AND srl.UpdateUserID <> @LoggedInUserId

	/* ...then take every live relation of the logger, not only this sensor's. */
	UPDATE [dbo].[SensorToLoggerRelation]
	SET UpdateUserID = @LoggedInUserId, UpdatedDate = SYSUTCDATETIME()
	WHERE [LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
	  AND [IsDeleted] = 0
	  AND (UpdateUserID IS NULL OR UpdateUserID <> @LoggedInUserId)

	/* The saver has this logger now: whatever told them it was taken from them is over. */
	UPDATE [dbo].[LoggerOwnershipTransfer]
	SET DismissedDate = SYSUTCDATETIME()
	WHERE [FromUserId] = @LoggedInUserId
	  AND [LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
	  AND DismissedDate IS NULL

	/* MBA-1056: never report success for a save the caller cannot see on page 2. The INSERT and
	   UPDATE above make this true by construction, so today it cannot fire: it is a guard, so that a
	   future change to either statement fails loudly instead of bringing the silent 200 back. */
	IF NOT EXISTS (SELECT 1 FROM [dbo].[SensorToLoggerRelation]
	               WHERE [SensorMeasurementDeviceId] = @SensorMeasurementDeviceId
	                 AND [LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
	                 AND [IsDeleted] = 0
	                 AND UpdateUserID = @LoggedInUserId)
		THROW 51003, 'The sensor-logger relation was saved but is not owned by the caller.', 1;

	/* MBA-843: the chosen resolution, on this sensor's live relation only. */
	IF @DecimalPlaces IS NOT NULL
		UPDATE [dbo].[SensorToLoggerRelation]
		SET DecimalPlaces = @DecimalPlaces, UpdatedDate = SYSUTCDATETIME()
		WHERE [SensorMeasurementDeviceId] = @SensorMeasurementDeviceId
		  AND [LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
		  AND [IsDeleted] = 0
		  AND (DecimalPlaces IS NULL OR DecimalPlaces <> @DecimalPlaces)

--Insert new data
	INSERT [dbo].[ChannelsToSensorRelation]([SensorMeasurementDeviceId],[LoggerMeasurementDeviceId],[ChannelNumber])
	SELECT @SensorMeasurementDeviceId,@LoggerMeasurementDeviceId, c.ChannelNumber
	FROM #Channels as c
	LEFT JOIN [dbo].[ChannelsToSensorRelation] as cr ON cr.[SensorMeasurementDeviceId] = @SensorMeasurementDeviceId
	                                                AND cr.[LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
													AND c.ChannelNumber = cr.ChannelNumber
							
	WHERE cr.[SensorMeasurementDeviceId] IS NULL

--In case if it was previously assigned revert deleted flag
--MBA-902: only when a list was actually supplied. An empty list is not a request to unassign
--         everything - that is what pressing refresh was doing.
    IF @HasChannels = 1
    BEGIN
        UPDATE cr
	    SET IsDeleted = IIF(c.ChannelNumber IS NULL,1,0),
		    UpdatedDate = SYSUTCDATETIME(),
		    UpdateUserID = @LoggedInUserId
	    FROM [dbo].[ChannelsToSensorRelation] as cr
	    LEFT JOIN #Channels as c ON cr.ChannelNumber = c.ChannelNumber
	    WHERE cr.[SensorMeasurementDeviceId] = @SensorMeasurementDeviceId
	          AND cr.[LoggerMeasurementDeviceId] = @LoggerMeasurementDeviceId
    END

	COMMIT
END TRY

BEGIN CATCH
	/* MBA-1056: re-raise. SELECT ERROR_MESSAGE() returned a result set nobody read, so a failed save
	   reached the app as success. */
	IF @@TRANCOUNT > 0 ROLLBACK;
	THROW;
END CATCH
END
GO
