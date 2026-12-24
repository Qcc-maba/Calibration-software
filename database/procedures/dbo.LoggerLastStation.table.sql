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
    dbo.LoggerStationComPort uses). A save with no station name (a page not on a station, an older
    installer) leaves the row as it was. Read by dbo.GetStationNetworkLoggers, which each station's
    ComServer calls for the network loggers to dial.

    Recorded only by a network ('IP') save on a station; any other save on a station deletes the row
    (review of #166), so a later network save made off any station does not make an old station dial it.
    The row holds no connection: MBA-1126 (USB or LAN per computer) is where a per-station connection
    choice is to be stored.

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
        CreateDate                DATETIME2(3)  NOT NULL
            CONSTRAINT DF_LoggerLastStation_CreateDate DEFAULT (SYSUTCDATETIME()),
        UpdatedDate               DATETIME2(3)  NULL,
        UpdateUserID              INT           NULL,

        CONSTRAINT PK_LoggerLastStation PRIMARY KEY CLUSTERED (LoggerMeasurementDeviceId),
        CONSTRAINT FK_LoggerLastStation_Logger
            FOREIGN KEY (LoggerMeasurementDeviceId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_LoggerLastStation_User
            FOREIGN KEY (UpdateUserID) REFERENCES dbo.Users (ID),
        CONSTRAINT CK_LoggerLastStation_WorkstationName
            CHECK (LEN(WorkstationName) > 0)
    );

    /* "the loggers set up on this station" - what each station's ComServer asks for */
    CREATE NONCLUSTERED INDEX IX_LoggerLastStation_Station
        ON dbo.LoggerLastStation (WorkstationName)
        INCLUDE (LoggerMeasurementDeviceId);
END
GO
