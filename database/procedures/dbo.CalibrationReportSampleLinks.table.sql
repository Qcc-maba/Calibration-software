/*
    dbo.CalibrationReportSampleLinks                                              MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    The devices whose report asked to be linked to its samples: one row per device, written at Send by
    dbo.LinkCalibrationReportSamples. The ranges themselves are in dbo.CalibrationReportSampleRanges.

    Why a row of its own (review of Calibration-software #131): a station that is offline, or slow, at
    Send copies its samples later. When dbo.SaveCalibrationSamples stores scans inside the cycles of a
    device listed here, it links that device again (dbo.RefreshCalibrationReportSampleRanges), so a
    report sent before its samples arrived still ends up linked to them (criterion 14).

    Keyed by OrderDetailsItemId (no foreign key: dbo.OrderDetailsItems has a composite primary key).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.CalibrationReportSampleLinks', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationReportSampleLinks
    (
        OrderDetailsItemId INT           NOT NULL,
        MbaReportNumber    NVARCHAR(50)  NULL,
        RequestedUtc       DATETIME2(3)  NOT NULL CONSTRAINT DF_CalibrationReportSampleLinks_RequestedUtc DEFAULT (SYSUTCDATETIME()),
        RequestedBy        INT           NULL,
        /* when its ranges were last worked out: at Send, and again whenever late samples arrived */
        LinkedUtc          DATETIME2(3)  NULL,
        /* a relink failed, or the Send's own did not finish (review of #131): dbo.SaveCalibrationSamples tries it
           again, at most 8 times, waiting 2^attempts minutes between tries */
        NeedsRelink          BIT           NOT NULL CONSTRAINT DF_CalibrationReportSampleLinks_NeedsRelink DEFAULT (0),
        RelinkAttempts       INT           NOT NULL CONSTRAINT DF_CalibrationReportSampleLinks_RelinkAttempts DEFAULT (0),
        LastRelinkAttemptUtc DATETIME2(3)  NULL,
        /* what the Send used, frozen (review of #131, decided by Ezequiel): the cycle windows in UTC,
           [{"fromUtc":"...","toUtc":"..."}], and the sensors' MABA numbers, ["31-98", ...]. A relink adds the
           ranges of scans that arrived late in these windows and never removes any; only a Send replaces them. */
        Windows              NVARCHAR(MAX) NULL,
        Sensors              NVARCHAR(MAX) NULL,
        /* the frozen windows' overall span, so an upload finds the devices it may add to by index before
           reading any JSON (review of #131: this table only grows) */
        WindowsFromUtc       DATETIME2(3)  NULL,
        WindowsToUtc         DATETIME2(3)  NULL,

        CONSTRAINT PK_CalibrationReportSampleLinks PRIMARY KEY CLUSTERED (OrderDetailsItemId)
    );
END
GO

/* earlier drafts of this table lacked these columns (only ever deployed on local copies) */
IF COL_LENGTH('dbo.CalibrationReportSampleLinks', 'NeedsRelink') IS NULL
    ALTER TABLE dbo.CalibrationReportSampleLinks
        ADD NeedsRelink BIT NOT NULL CONSTRAINT DF_CalibrationReportSampleLinks_NeedsRelink DEFAULT (0);
IF COL_LENGTH('dbo.CalibrationReportSampleLinks', 'RelinkAttempts') IS NULL
    ALTER TABLE dbo.CalibrationReportSampleLinks
        ADD RelinkAttempts INT NOT NULL CONSTRAINT DF_CalibrationReportSampleLinks_RelinkAttempts DEFAULT (0),
            LastRelinkAttemptUtc DATETIME2(3) NULL,
            Windows NVARCHAR(MAX) NULL,
            Sensors NVARCHAR(MAX) NULL;
IF COL_LENGTH('dbo.CalibrationReportSampleLinks', 'WindowsFromUtc') IS NULL
    ALTER TABLE dbo.CalibrationReportSampleLinks ADD WindowsFromUtc DATETIME2(3) NULL, WindowsToUtc DATETIME2(3) NULL;
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_CalibrationReportSampleLinks_WindowsSpan'
                                             AND object_id = OBJECT_ID(N'dbo.CalibrationReportSampleLinks'))
    CREATE NONCLUSTERED INDEX IX_CalibrationReportSampleLinks_WindowsSpan
        ON dbo.CalibrationReportSampleLinks (WindowsToUtc)
        INCLUDE (WindowsFromUtc);
GO
