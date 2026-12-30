/*
    dbo.LoggerLastStation                                                               MBA-1071
    ---------------------------------------------------------------------------------------------
    The calibration station PC each logger was last set up on: one row per logger.

    A network logger (Connection 'IP', a DAQ-9600 or similar) takes one client at a time, so exactly
    one station may dial it. That used to be "the station of the calibrator who saved it last", which
    breaks how the lab works (Nofar, Jira MBA-1071 comment 39310): a calibrator going out takes
    several computers and loggers, and in-house loggers sit on shared computers signed in under a
    general account ("Temp computer 1"), so one calibrator account is on several stations at once.
    The logger belongs to the computer it was set up on instead. To move it, open its setup on the
    other computer and save it there.

    Written only by dbo.AssignMeasurmentDevicesToCalibrator, when the app names the station it runs on
    (@WorkstationName, which ComServer reports as Environment.MachineName - the same name MBA-1122's
    dbo.LoggerStationComPort used; that table was dropped in MBA-1129). A save with no station name (a page not on a station, an older
    installer) leaves the row as it was. Read by dbo.GetStationNetworkLoggers, which each station's
    ComServer calls for the network loggers to dial.

    MBA-1126 (2026-12-24): the row also holds the connection chosen on that station, COM (USB cable)
    or IP (the network). A logger that has both is plugged in by USB on one computer and reached over
    the network on another (Nofar, Jira MBA-1071 comment 39310, point 2). Every COM or IP save on a
    station writes the row, so the station is where the logger is now and Connection is how that
    station talks to it. A station save no longer writes MeasurementDevices.Connection when it is COM
    or IP; it is then the default for every other station and for a page that is not on a station.
    Any other value there (imported 'RS-232', 'USB + LAN', NULL) is replaced by the station's choice,
    because ComServer reads the baud rate from the digits in Connection (review of #168). A save on a station
    with any other protocol still deletes the row. A USB save keeps the row (as COM) where #166 deleted
    it, and the station still dials only an IP row, so a later network save made off any station still
    does not make the old station dial it.

    Starts empty: nothing records which computer each network logger sits on today, so each one is
    dialled only after its setup is saved once on its station (on PROD none had a sensor relation on
    2026-12-14 anyway).

    WorkstationName compares case-insensitively under the database collation; PC names are
    case-insensitive in Windows too.
*/
IF OBJECT_ID('dbo.LoggerLastStation', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.LoggerLastStation
    (
        LoggerMeasurementDeviceId INT           NOT NULL,
        WorkstationName           NVARCHAR(128) NOT NULL,
        /* MBA-1126: how this station talks to the logger; on an existing table, schema/dbo.LoggerLastStation.Connection.sql */
        [Connection]              NVARCHAR(10)  NOT NULL,
        CreateDate               DATETIME2(3)  NOT NULL
            CONSTRAINT DF_LoggerLastStation_CreateDate DEFAULT (SYSUTCDATETIME()),
        UpdatedDate               DATETIME2(3)  NULL,
        UpdateUserID              INT           NULL,

        CONSTRAINT PK_LoggerLastStation PRIMARY KEY CLUSTERED (LoggerMeasurementDeviceId),
        CONSTRAINT FK_LoggerLastStation_Logger
            FOREIGN KEY (LoggerMeasurementDeviceId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_LoggerLastStation_User
            FOREIGN KEY (UpdateUserID) REFERENCES dbo.Users (ID),
        CONSTRAINT CK_LoggerLastStation_WorkstationName
            CHECK (LEN(WorkstationName) > 0),
        CONSTRAINT CK_LoggerLastStation_Connection
            CHECK ([Connection] IN (N'COM', N'IP'))
    );

    /* "the loggers set up on this station" - what each station's ComServer asks for */
    CREATE NONCLUSTERED INDEX IX_LoggerLastStation_Station
        ON dbo.LoggerLastStation (WorkstationName)
        INCLUDE (LoggerMeasurementDeviceId);
END
GO
