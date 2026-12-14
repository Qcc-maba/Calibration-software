/*
    dbo.CalibrationReportSampleRanges                                             MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Which samples a device's report used: one row per logger and time range (UTC), written at Send by
    dbo.SaveCalibrationReportSampleRanges. The samples themselves are in dbo.CalibrationSamples, keyed by
    logger and scan time, so a report's samples are "these loggers between these times" - several
    devices in one chamber share the same scans, which are stored once.

    Criterion 14 (Jira MBA-1012): when the report is generated, the session's samples are saved in the
    database, linked to the report, and stay there.

    Keyed by OrderDetailsItemId (the app-wide id of a device, as dbo.CalibrationReportFile; no foreign
    key, because dbo.OrderDetailsItems has a composite primary key), the logger and the range start.
    A Send again replaces the device's whole set. MbaReportNumber is kept as sent, for reading the
    rows without a join.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.CalibrationReportSampleRanges', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationReportSampleRanges
    (
        OrderDetailsItemId INT           NOT NULL,
        LoggerKey          NVARCHAR(64)  NOT NULL,
        FromUtc            DATETIME2(3)  NOT NULL,
        ToUtc              DATETIME2(3)  NOT NULL,
        MbaReportNumber    NVARCHAR(50)  NULL,
        CreatedUtc         DATETIME2(3)  NOT NULL CONSTRAINT DF_CalibrationReportSampleRanges_CreatedUtc DEFAULT (SYSUTCDATETIME()),
        CreatedBy          INT           NULL,

        CONSTRAINT PK_CalibrationReportSampleRanges PRIMARY KEY CLUSTERED (OrderDetailsItemId, LoggerKey, FromUtc),
        CONSTRAINT CK_CalibrationReportSampleRanges_Range CHECK (ToUtc >= FromUtc)
    );
END
GO
