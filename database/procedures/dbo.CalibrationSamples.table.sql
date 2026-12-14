/*
    dbo.CalibrationSamples                                                        MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Every logger scan of a calibration, one row per logger + channel + scan, copied from the
    station's session journal (VCT, C:\ProgramData\MABA\Sessions). Until now readings lived only in
    the browser and the Excel export (MBA-485); Nofar's decision of 04.11.2026 (Jira MBA-1012 38134)
    is that all of a session's samples go to the database once the report is generated, linked to it,
    and stay there. Design: Jira MBA-1012 38930.

    Written only by dbo.SaveCalibrationSamples, which inserts the rows that are not here yet: the
    station page uploads continuously while online and again at Send, so the same scan arrives more
    than once and must never be stored twice.

    Key: LoggerKey + ScanTimeUtc + Channel.
      LoggerKey    the logger's MABA id as the session bound it at that scan, else its serial and the
                   station: 'FLUKE,2625A@CAL-07', cut to 64 characters (every 2625A says FLUKE,2625A; two
                   unbound ones on one station still cannot be told apart).
      ScanTimeUtc  the scan's instant. The station's local time repeats for an hour when the clocks
                   go back, so local time cannot be the key; VCT resolves the repeated hour per logger
                   in scan order (the first pass, then the second).
      Channel      the logger's channel number.
    Clustered on the key: the reads are "this logger between these times", and a resend lands on the
    rows it duplicates.

    Values:
      RawValue  as the logger read it; NULL with a Flag.
      Value     corrected as the screen showed it (the sensor's certificate pinned by the session, the
                same CorrectionMath the live path uses); NULL when there was no reading or no
                certificate to correct it with. The raw value and the sensor are kept so it can be
                worked out again.
      Flag      'D' disconnected, 'M' missing from the logger's reply; NULL for a reading.
    Times: ScanTimeLocal is the station's wall clock, as the graph, the markers and the cycles use it.

    SessionId + Seq say where the row came from on the station (for support; not unique across
    stations). CreatedUtc / CreatedBy: when and by whom it was uploaded.

    Size: a 2625A scanning 20 channels every 10 s is 172,800 rows a day.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.CalibrationSamples', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationSamples
    (
        LoggerKey      NVARCHAR(64)  NOT NULL,
        ScanTimeUtc    DATETIME2(3)  NOT NULL,
        Channel        SMALLINT      NOT NULL,
        ScanTimeLocal  DATETIME2(3)  NOT NULL,
        LoggerSerial   NVARCHAR(64)  NULL,
        SensorMabaId   NVARCHAR(50)  NULL,
        RawValue       FLOAT         NULL,
        Value          FLOAT         NULL,
        Units          NVARCHAR(30)  NULL,
        Flag           CHAR(1)       NULL,
        SessionId      NVARCHAR(64)  NOT NULL,
        Seq            BIGINT        NOT NULL,
        CreatedUtc     DATETIME2(3)  NOT NULL CONSTRAINT DF_CalibrationSamples_CreatedUtc DEFAULT (SYSUTCDATETIME()),
        CreatedBy      INT           NULL,

        CONSTRAINT PK_CalibrationSamples PRIMARY KEY CLUSTERED (LoggerKey, ScanTimeUtc, Channel),
        CONSTRAINT CK_CalibrationSamples_Flag CHECK (Flag IS NULL OR Flag IN ('D', 'M')),
        CONSTRAINT CK_CalibrationSamples_Reading CHECK (Flag IS NOT NULL OR RawValue IS NOT NULL)
    );

    /* "where did this upload stop" and support questions about one station session */
    CREATE NONCLUSTERED INDEX IX_CalibrationSamples_Session
        ON dbo.CalibrationSamples (SessionId, Seq);
END
GO

/* dbo.RefreshCalibrationReportSampleRanges: "which loggers carried these sensors during these cycles", the
   cycle windows converted to UTC (review of #131). An earlier draft indexed local time; it is replaced. */
IF EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_CalibrationSamples_SensorTime'
                                         AND object_id = OBJECT_ID(N'dbo.CalibrationSamples'))
    DROP INDEX IX_CalibrationSamples_SensorTime ON dbo.CalibrationSamples;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_CalibrationSamples_SensorUtc'
                                             AND object_id = OBJECT_ID(N'dbo.CalibrationSamples'))
    CREATE NONCLUSTERED INDEX IX_CalibrationSamples_SensorUtc
        ON dbo.CalibrationSamples (SensorMabaId, ScanTimeUtc);
GO
