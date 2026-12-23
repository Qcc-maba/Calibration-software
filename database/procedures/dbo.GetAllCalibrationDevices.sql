/*
    dbo.GetAllCalibrationDevices
    ---------------------------------------------------------------------------------------------
    Original author: Eduard Kudlaiev, 28/05/2025 (MABA-43)
    Backs the logger and sensor pickers in the calibration wizard, and the logger-connection popup.

    2026-08-24 (MBA-902): three fixes, all visible in that popup.

    1. מס' נקודות always showed 0. ChannelsNumber was sourced from md.Channels, which is NULL on
       every one of the loggers - Channels is populated on 152 rows and all of them are sensors.
       The logger's channel count lives in md.ConnectionPoints (21-142 = 21, 31-80 = 61,
       21-702 = 82), which no procedure returned. Now COALESCE(ConnectionPoints, Channels), so
       loggers report their real count and nothing that relied on Channels loses it.

    2. No ORDER BY at all, so the picker listed devices in whatever order the join produced and the
       order changed between calls. Sorted on MabaID's two numeric segments rather than as text,
       so 21-17 precedes 21-131; a plain text sort puts 21-131 first because '1' sorts before '7'.

    3. Classifying the previously unclassified devices took the logger class from 35 rows to 454,
       and the picker filled up with registry entries the system cannot actually talk to - a
       calibrator selecting 30-1100 would be selecting a device with no connection at all. A logger
       is now offered only if its Connection mentions USB, LAN or IP.

       That rule is not new: the WHERE clause already carried it, commented out, as
       "AND md.Connection IS NOT NULL AND md.Connection <> N'אוגר אלחוטי'". This turns the same
       intent back on.

       The test is "has a connection at all", not "USB or LAN". Of the 35 loggers that carry a
       connection value, 26 are USB / LAN / IP and 9 are plain RS-232 - and those 9 are real
       working loggers, the ones showing 1 and 2 connection points. Filtering on USB/LAN alone
       would silently drop them. Wireless loggers stay excluded, as the original comment intended.

       Pass @ConnectableLoggersOnly = 0 to get the unfiltered list, including the 396 registry
       entries that have no connection value at all.

    The filter applies to loggers only. Sensors carry connection values like 2W and 4W, which
    describe wiring rather than a link to this system, and must not be filtered by it.

    2026-12-10 (MBA-939): CertificateStatus, so the master picker can mark a record that can never
    be compensated, and the dash shown in place of a compensated value can say why.

        Certificate    a live certificate (dbo.DeviceCorrectionSets, with at least one point).
        NoCertificate  no certificate, but a real instrument: a serial number, or a calibration date
                       on the device or on any of its ranges. The certificate may still be entered.
        Unidentified   none of these. The record refers to no instrument anywhere and will never
                       have a certificate: choose another master.
        NULL           the NO_SENSOR placeholder, which is never compensated by design.

    Missing corrections alone do not make a record Unidentified - a real instrument whose
    certificate has not been entered is NoCertificate. The certificate test reads
    DeviceCorrectionSets, not dbo.MeasurementDevicesCorrections, which since MBA-950 is only an
    archive kept for the SSIS watermark. A temperature/humidity device with a certificate for one
    quantity only is still Certificate; the per-quantity answer is fnCurrentDeviceCorrectionSet's.

    STAGE 10/12, rows this procedure returns: 1,030 Certificate, 461 NoCertificate, 35 Unidentified
    (6 of them sensors). The ticket's 359 bare records still exist, but 324 have no MainClassId, so
    the JOIN to MeasurementDevicesMainClasses below already keeps them out of every picker - 31-30,
    the record that started the ticket, among them. Records are marked, not hidden: hiding one that
    someone is half-way through creating would lose it.

    2026-12-23 (MBA-1019, Jira 39193): the sensor list (@MeasurementDevicesMainClassId = 2) also
    returns the merged temperature/humidity loggers - data loggers (class 7) that have ranges in
    dbo.MeasurementDeviceRanges, e.g. 30-1161. Before the merge their -1 / -2 records were sensors
    (class 2) and every sensor picker had them; after it, a chamber position (page 2), a Pointer
    import or a manual sensor pick could no longer find them. The connectable-loggers filter is not
    applied to the sensor list: it only ever removed class 7 rows, and the merged loggers have no
    connection value (571 of 571 on STAGE 23/12), so it would hide exactly the rows added here.
    Their class stays 7, so the logger list (@MeasurementDevicesMainClassId = 7) is unchanged.
    PR #161 review: the full list (no class passed) keeps them too, since the app looks configured
    sensors up in it (getSensorsConfiguredByUser, the position picker, getChannelAssignments) and
    the report's Additional Equipment list reads it. The same rule - a sensor, or a data logger
    with a live range - is in dbo.AssignMeasurmentDevicesToCalibrator and
    dbo.GetSensorsConfiguredByCalibrator.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetAllCalibrationDevices]
@MeasurementDevicesMainClassId INT = NULL,
@CalibrationDeviceId INT = NULL,
@ApplyFilterByDevicesParents BIT = 0,
@ConnectableLoggersOnly BIT = 1
AS
BEGIN

	DECLARE @DataLoggerClassId INT = 7;
	DECLARE @SensorClassId INT = 2;

	/* MBA-939: CONCAT returns NVARCHAR(4000) unless one argument is MAX, and the statement passed
	   4,000 characters with CertificateStatus - truncated, it failed with a syntax error that moved
	   with the parameters. The first argument keeps it MAX. */
	DECLARE @sql NVARCHAR(MAX) =
	CONCAT(
	CAST(N'' AS NVARCHAR(MAX)),
	'
	SELECT md.[ID]
		  ,md.[MabaID]
		  ,md.[Model]
		  ,md.[SerialNumber]
		  ,md.[CalibrationDate] AS [LastCalibrationDate]
		  ,md.[NextCalibration]
		  ,NULL AS [Status]
		  ,mc.NameHebrew
		  ,mc.NameEnglish
		  ,md.UnitId
		  ,u.ShortNameHe AS UnitName
		  ,md.WorkRangeUnitId
		  ,u2.ShortNameHe as WorkRangeUnitName
		  ,md.WorkRangeMin	as LowerDomainBorder
		  ,md.WorkRangeMax as UpperDomainBorder 
		  /* MBA-902: the second range, for sensors that measure temperature and humidity at once */
		  ,md.WorkRangeMin2 as LowerDomainBorder2
		  ,md.WorkRangeMax2 as UpperDomainBorder2
		  ,u3.ShortNameHe as WorkRangeUnitName2
		  ,m.NameHe as MeasurmentName
		  ,d.[MainCategoryName] as DepartmentName
		  ,md.[IP]
		  ,COALESCE(md.Resolution,60) as Resolution
		  /* MBA-843: supported resolution in decimal places (kyulan DefaultPrecision / HighestPrecision);
		     NULL = unknown. Not the Resolution column above, which is something else. */
		  ,md.DefaultDecimalPlaces
		  ,md.HighestDecimalPlaces
		  /* MBA-902: a logger''s channel count is ConnectionPoints; Channels is a sensor column */
		  ,COALESCE(md.ConnectionPoints, md.Channels) as ChannelsNumber
		  ,md.ConnectionPoints
		  ,md.Connection
		  ,md.MeasurementId	
		  ,md.MainClassId	
		  ,md.SubClassId
		  ,u.MeasurementDeviceUnitGroupId
		  /* MBA-1019: the ranges of a merged temperature/humidity device (NULL for any other device,
		     whose single range is the columns above); Temperature first */
		  ,(SELECT r.MeasurementId, r.RangeMin, r.RangeMax, r.UnitId, un.ShortNameEn AS UnitName, r.Resolution,
		           r.AllowMinOutOfRange, r.AllowMaxOutOfRange, r.CalibrationDate, r.NextCalibration, r.LegacyMabaID,
		           r.DefaultDecimalPlaces, r.HighestDecimalPlaces
		    FROM dbo.MeasurementDeviceRanges AS r
		    LEFT JOIN dbo.MeasurementDeviceUnits AS un ON un.MeasurementDeviceUnitId = r.UnitId
		    WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0
		    ORDER BY CASE WHEN un.ShortNameEn = N''%RH'' THEN 1 ELSE 0 END, r.MeasurementId
		    FOR JSON PATH) AS RangesJson
		  /* MBA-939: can this device ever compensate a reading? See the header. */
		  ,CASE WHEN md.MabaID = N''NO_SENSOR'' THEN NULL
		        WHEN EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS cs
		                     WHERE cs.MeasurementDevicesId = md.ID AND cs.IsDeleted = 0
		                       AND EXISTS (SELECT 1 FROM dbo.DeviceCorrectionPoints AS cp
		                                   WHERE cp.DeviceCorrectionSetId = cs.DeviceCorrectionSetId))
		             THEN N''Certificate''
		        WHEN NULLIF(LTRIM(RTRIM(md.SerialNumber)), N'''') IS NOT NULL
		          OR md.CalibrationDate IS NOT NULL
		          OR EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS cr
		                     WHERE cr.MeasurementDevicesId = md.ID AND cr.IsDeleted = 0
		                       AND cr.CalibrationDate IS NOT NULL)
		             THEN N''NoCertificate''
		        ELSE N''Unidentified'' END AS CertificateStatus
	  FROM [dbo].[MeasurementDevices] as md
	  JOIN [dbo].[MeasurementDevicesMainClasses] as mc ON md.MainClassId = mc.Id
	  LEFT JOIN [dbo].[MeasurementDeviceUnits] as u ON md.UnitId = u.MeasurementDeviceUnitId
	  LEFT JOIN [dbo].[MeasurementDeviceUnits] as u2 ON md.WorkRangeUnitId = u2.MeasurementDeviceUnitId
	  LEFT JOIN [dbo].[MeasurementDeviceUnits] as u3 ON md.WorkRangeUnitId2 = u3.MeasurementDeviceUnitId
	  LEFT JOIN [dbo].[Measurements] as m ON md.MeasurementId = m.ID
	  LEFT JOIN [dbo].[MainCategories] as d ON md.MainCategoryId = d.ID
	  WHERE md.RemoveDate IS NULL AND md.IsDeleted = 0
	  '
	  /* MBA-1019: the sensor list also holds the merged temperature/humidity loggers (see the header) */
	  ,CASE WHEN @MeasurementDevicesMainClassId = @SensorClassId
	         THEN ' AND (md.MainClassId = '+CAST(@SensorClassId as NVARCHAR(50))+
	              ' OR (md.MainClassId = '+CAST(@DataLoggerClassId as NVARCHAR(50))+
	              ' AND EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS mr WHERE mr.MeasurementDevicesId = md.ID AND mr.IsDeleted = 0))) '
	        WHEN @MeasurementDevicesMainClassId IS NOT NULL THEN' AND md.MainClassId = '+CAST(@MeasurementDevicesMainClassId as NVARCHAR(50))+' '
	        ELSE ' ' END
	  ,CASE WHEN @CalibrationDeviceId IS NOT NULL THEN' AND md.[ID] = '+CAST(@CalibrationDeviceId as NVARCHAR(50))+' ' ELSE ' ' END
	  /* MBA-902: only loggers this system can actually connect to. Never applied to sensors.
	     MBA-939 review: the Hebrew literal must be N'...'. As a plain literal it became '????' in
	     this database's Latin collation, so the wireless exclusion never matched (no logger
	     carried that value on STAGE 10/12, so the list did not change). */
	  ,CASE WHEN @ConnectableLoggersOnly = 1 AND @CalibrationDeviceId IS NULL
	             /* MBA-1019: not on the sensor list, whose only class 7 rows are the merged loggers */
	             AND ISNULL(@MeasurementDevicesMainClassId, 0) <> @SensorClassId
	         THEN ' AND (md.MainClassId <> '+CAST(@DataLoggerClassId as NVARCHAR(50))+
	              ' OR (md.Connection IS NOT NULL AND LEN(LTRIM(RTRIM(md.Connection))) > 0'+
	              N'     AND md.Connection <> N''אוגר אלחוטי'')'+
	              /* MBA-1019 (PR #161 review): the full list (no class) keeps the merged loggers - the
	                 configured-sensor lookups and the Additional Equipment list read it. The logger
	                 list (class 7) still leaves them out. */
	              CASE WHEN @MeasurementDevicesMainClassId IS NULL
	                   THEN ' OR EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges AS mr2 WHERE mr2.MeasurementDevicesId = md.ID AND mr2.IsDeleted = 0)'
	                   ELSE '' END+
	              ') '
	         ELSE ' ' END
	  /* MBA-902: numeric order on MabaID; anything not shaped nn-nnn sorts last */
	  ,'
	  ORDER BY IIF(TRY_CAST(LEFT(md.MabaID, CHARINDEX(''-'', md.MabaID + ''-'') - 1) AS INT) IS NULL, 1, 0),
	           TRY_CAST(LEFT(md.MabaID, CHARINDEX(''-'', md.MabaID + ''-'') - 1) AS INT),
	           TRY_CAST(LEFT(STUFF(md.MabaID, 1, CHARINDEX(''-'', md.MabaID + ''-''), ''''),
	                         CHARINDEX(''/'', STUFF(md.MabaID, 1, CHARINDEX(''-'', md.MabaID + ''-''), '''') + ''/'') - 1) AS INT),
	           md.MabaID
	  '
	  )

	EXEC sp_executesql @sql

END
