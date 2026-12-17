/*
    dbo.CalibrationManualReadings                                                    MBA-634
    ---------------------------------------------------------------------------------------------
    Every reading of a manual chamber calibration (Jira MBA-634 39082, 39089): with no logger, the
    calibrator types the Master Instrument's readings on the station, one per map position and time.
    Each one is a ManualReading event in the station's session journal, where VCT corrects it with
    the master's certificate (the same CorrectionMath as a logger's reading). The station page copies
    them here through dbo.SaveCalibrationManualReadings; the decision to keep them in the database
    is Ezequiel's (39082, decision 3), as Nofar's 04.11.2026 decision keeps a logger's samples.

    One row per reading, as it stands: an edit on the station replaces the row, a delete marks it
    IsDeleted (nothing is removed - the journal keeps every version too).

    Key: ReadingId - the station page's own id for the reading (a GUID as text), the same in every
    version of it. ChangedUtc + SessionId + Seq say which version the row holds: the page sends a
    reading again whenever it copies, and an older version never overwrites a newer one.

    Values:
      RawValue    as the calibrator typed it (the instrument's reading).
      Value       corrected with the master's certificate; NULL when there was none to correct it with.
      Correction  'certificate', 'noCertificate' (none on file) or 'unavailable' (not read).
    Times: ReadingTimeLocal is the station's wall clock, as the graph and the cycles use it;
    ReadingTimeUtc its instant (in the hour that repeats when the clocks go back, the first pass).

    The readings behind a device's report: dbo.fnReportManualReadings (the device's readings inside
    the cycle windows its Send froze in dbo.CalibrationReportSampleLinks).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.CalibrationManualReadings', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationManualReadings
    (
        ReadingId          NVARCHAR(64)  NOT NULL,
        OrderDetailsItemId INT           NOT NULL,
        MasterMabaId       NVARCHAR(64)  NOT NULL,
        Channel            SMALLINT      NOT NULL,
        PointName          NVARCHAR(100) NULL,
        ReadingTimeLocal   DATETIME2(0)  NOT NULL,
        ReadingTimeUtc     DATETIME2(0)  NOT NULL,
        RawValue           FLOAT         NOT NULL,
        Value              FLOAT         NULL,
        Correction         VARCHAR(20)   NULL,
        Units              NVARCHAR(30)  NULL,
        IsDeleted          BIT           NOT NULL CONSTRAINT DF_CalibrationManualReadings_IsDeleted DEFAULT (0),
        SessionId          NVARCHAR(64)  NOT NULL,
        Seq                BIGINT        NOT NULL,
        ChangedUtc         DATETIME2(3)  NOT NULL,
        CreatedUtc         DATETIME2(3)  NOT NULL CONSTRAINT DF_CalibrationManualReadings_CreatedUtc DEFAULT (SYSUTCDATETIME()),
        CreatedBy          INT           NULL,
        UpdatedUtc         DATETIME2(3)  NULL,
        UpdatedBy          INT           NULL,
        CONSTRAINT PK_CalibrationManualReadings PRIMARY KEY CLUSTERED (ReadingId)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_CalibrationManualReadings_Device' AND object_id = OBJECT_ID('dbo.CalibrationManualReadings'))
    CREATE INDEX IX_CalibrationManualReadings_Device
        ON dbo.CalibrationManualReadings (OrderDetailsItemId, ReadingTimeUtc)
        INCLUDE (Channel, Value, IsDeleted);
GO
