/*
    dbo.LoggerStationComPort                                                            MBA-1122
    ---------------------------------------------------------------------------------------------
    The COM port a serial logger was last saved on, per calibration station PC.

    A COM port belongs to the PC the logger is plugged into, not to the logger. It used to be stored
    once, in MeasurementDevices.IP, so the next station to use a logger got the previous station's
    port: pre-filled in the app's logger setup, and opened by that station's ComServer
    (CalibratorLoggerSettingsFromDb applies GetLogersConfiguredByCalibrator's CommunicationDetails to
    the serial tunnel). Loggers do move between stations (Ezequiel, Jira MBA-1122 comment 39231).

    Written only by dbo.AssignMeasurmentDevicesToCalibrator, when the app names the station it runs
    on (@WorkstationName, which ComServer reports as Environment.MachineName). Read by
    dbo.GetLogersConfiguredByCalibrator and dbo.GetLoggerStationComPorts. A station with no row for a
    logger falls back to the value on the logger row (decision 1 on MBA-1122), which a station-named
    save no longer overwrites.

    WorkstationName compares case-insensitively under the database collation; PC names are
    case-insensitive in Windows too.
*/
IF OBJECT_ID('dbo.LoggerStationComPort', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.LoggerStationComPort
    (
        LoggerStationComPortId    INT IDENTITY(1,1) NOT NULL,
        LoggerMeasurementDeviceId INT           NOT NULL,
        WorkstationName           NVARCHAR(128) NOT NULL,
        COMAddress                NVARCHAR(10)  NOT NULL,
        CreateDate                DATETIME2(3)  NOT NULL
            CONSTRAINT DF_LoggerStationComPort_CreateDate DEFAULT (SYSUTCDATETIME()),
        UpdatedDate               DATETIME2(3)  NULL,
        UpdateUserID              INT           NULL,

        CONSTRAINT PK_LoggerStationComPort PRIMARY KEY CLUSTERED (LoggerStationComPortId),
        CONSTRAINT UQ_LoggerStationComPort_Logger_Station
            UNIQUE (LoggerMeasurementDeviceId, WorkstationName),
        CONSTRAINT FK_LoggerStationComPort_Logger
            FOREIGN KEY (LoggerMeasurementDeviceId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_LoggerStationComPort_User
            FOREIGN KEY (UpdateUserID) REFERENCES dbo.Users (ID),
        /* the app offers COM1..COM20; anything else is not a port the station could open */
        CONSTRAINT CK_LoggerStationComPort_COMAddress
            CHECK (COMAddress LIKE 'COM[1-9]' OR COMAddress LIKE 'COM[1-9][0-9]' OR COMAddress LIKE 'COM[1-2][0-9][0-9]'),
        CONSTRAINT CK_LoggerStationComPort_WorkstationName
            CHECK (LEN(WorkstationName) > 0)
    );

    /* "every port saved on this station" - what the logger setup pre-fills from */
    CREATE NONCLUSTERED INDEX IX_LoggerStationComPort_Station
        ON dbo.LoggerStationComPort (WorkstationName)
        INCLUDE (LoggerMeasurementDeviceId, COMAddress);
END
GO
