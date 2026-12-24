/*
    dbo.LoggerLastStation.Connection                                                    MBA-1126
    ---------------------------------------------------------------------------------------------
    The connection chosen on the station a logger was last set up on: COM (USB cable) or IP (the
    network). A logger that has both is plugged in by USB on one computer and reached over the network
    on another (Nofar, Jira MBA-1071 comment 39310, point 2). The logger row's single Connection made a
    USB choice on one computer a USB logger everywhere, so no station dialled it any more.

    Before MBA-1126 only a network ('IP') save on a station created a row (MBA-1071, review of #166),
    so every existing row is an IP row: the add fills them with 'IP' and then drops the temporary
    default, so a writer that forgets the column fails instead of recording a network logger.

    Run before deploying the MBA-1126 versions of dbo.AssignMeasurmentDevicesToCalibrator,
    dbo.GetStationNetworkLoggers, dbo.GetLogersConfiguredByCalibrator and
    dbo.GetLoggerStationConnections. dbo.LoggerLastStation.table.sql creates the column on a database
    that has no table yet. Replayable.
*/
IF COL_LENGTH('dbo.LoggerLastStation', 'Connection') IS NULL
BEGIN
    ALTER TABLE dbo.LoggerLastStation
        ADD [Connection] NVARCHAR(10) NOT NULL
            CONSTRAINT DF_LoggerLastStation_Connection_Backfill DEFAULT (N'IP') WITH VALUES;

    ALTER TABLE dbo.LoggerLastStation DROP CONSTRAINT DF_LoggerLastStation_Connection_Backfill;
END
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints
               WHERE parent_object_id = OBJECT_ID('dbo.LoggerLastStation') AND name = 'CK_LoggerLastStation_Connection')
    ALTER TABLE dbo.LoggerLastStation
        ADD CONSTRAINT CK_LoggerLastStation_Connection CHECK ([Connection] IN (N'COM', N'IP'));
GO
