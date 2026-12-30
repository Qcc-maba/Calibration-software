/*
    Drop-LoggerStationComPort.sql                                                       MBA-1129
    ---------------------------------------------------------------------------------------------
    Drops dbo.GetLoggerStationComPorts and the table dbo.LoggerStationComPort (both MBA-1122): the COM
    port a serial logger was saved on, per station PC.

    No station ever used that port (Jira 39336): ComServer read it only with a calibrator e-mail, which a
    station does not have at startup, and a sign-in applied it after the serial ports were already open.
    VCT finds serial loggers by itself (*IDN? on every port), so the port is no longer asked for or kept.

    Rows when written (2026-12-29): STAGE 2, both from the NOFAR bench test (21-337 COM6, 21-297 COM1);
    PROD has neither object (MBA-1122 had not reached PROD). They are listed below before the drop.

    ORDER: run this LAST - only once the app version without the logger dialog's port picker (MBA-1129 app
    PR) is deployed. The app before it calls dbo.GetLoggerStationComPorts whenever it knows the station name,
    and keeps Confirm disabled for a COM logger until that call succeeds; dropping the procedure first
    blocks Confirm for every USB logger (review of #181). The 51129 check below sees only SQL modules, so it
    cannot catch that. Before this, deploy the new dbo.AssignMeasurmentDevicesToCalibrator,
    dbo.GetLogersConfiguredByCalibrator and dbo.GetLoggerStationConnections. This script refuses (51129) while any module other than
    dbo.GetLoggerStationComPorts still references the table in code (sys.sql_expression_dependencies,
    which ignores comments), so an old app's COM save can't hit a missing table.

    @Apply = 0 (default) only reports what exists and what would be dropped. Idempotent: a second run
    finds nothing.
*/
SET NOCOUNT ON;

DECLARE @Apply BIT = 0;

DECLARE @Users NVARCHAR(MAX) =
(
    /* code references only: the MBA-1129 versions still name the table in their header comments */
    SELECT STRING_AGG(CONCAT(s.name, N'.', o.name), N', ')
    FROM sys.sql_expression_dependencies AS d
    JOIN sys.objects AS o ON o.object_id = d.referencing_id
    JOIN sys.schemas AS s ON s.schema_id = o.schema_id
    WHERE d.referenced_entity_name = N'LoggerStationComPort'
      AND d.referencing_id <> ISNULL(OBJECT_ID(N'dbo.GetLoggerStationComPorts'), 0)
      AND o.parent_object_id <> ISNULL(OBJECT_ID(N'dbo.LoggerStationComPort', N'U'), 0)   -- its own CHECKs go with it
);

SELECT DB_NAME() AS DatabaseName,
       Name = o.name, o.type_desc, o.create_date, o.modify_date,
       Action = CASE WHEN @Users IS NOT NULL THEN N'REFUSED: still used by ' + @Users
                     WHEN @Apply = 1 THEN N'dropped' ELSE N'would drop' END
FROM sys.objects AS o
WHERE o.object_id IN (OBJECT_ID(N'dbo.GetLoggerStationComPorts'), OBJECT_ID(N'dbo.LoggerStationComPort', N'U'));

/* the rows that go with the table, for the record */
IF OBJECT_ID(N'dbo.LoggerStationComPort', N'U') IS NOT NULL
    EXEC sys.sp_executesql N'
        SELECT p.LoggerStationComPortId, md.MabaID, p.WorkstationName, p.COMAddress,
               p.CreateDate, p.UpdatedDate, p.UpdateUserID
        FROM dbo.LoggerStationComPort AS p
        LEFT JOIN dbo.MeasurementDevices AS md ON md.ID = p.LoggerMeasurementDeviceId
        ORDER BY p.LoggerStationComPortId;';

IF @Users IS NOT NULL
BEGIN
    DECLARE @Msg NVARCHAR(2000) = CONCAT(N'dbo.LoggerStationComPort is still used by ', @Users,
                                         N'. Deploy their MBA-1129 versions first; nothing was dropped.');
    THROW 51129, @Msg, 1;
END

IF @Apply = 1
BEGIN
    DROP PROCEDURE IF EXISTS dbo.GetLoggerStationComPorts;
    DROP TABLE IF EXISTS dbo.LoggerStationComPort;
END;
