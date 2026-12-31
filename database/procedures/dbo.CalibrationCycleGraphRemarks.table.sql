/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF), as for dbo.CalibrationCycleMarkers. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.CalibrationCycleGraphRemarks                                                      MBA-1148
    ---------------------------------------------------------------------------------------------
    The remarks a calibrator added on a chamber cycle's graph (Calibration Graph or Summary graph):
    a point on the graph - a time and a value - with a text. Until MBA-1148 they lived only in the
    browser's memory, so a reload, a crash or reopening the station shortcut lost them, and the
    report had none unless they were typed again (found in the MBA-1089 test, 2026-12-22, and in the
    1.6.19 station tests).

    What a remark belongs to: one cycle, by the key of dbo.CalibrationCycles
    (OrderDetailsItemId, CalibrationCycleStartDate), as dbo.CalibrationCycleMarkers. Changing a
    cycle's start time carries its remarks along (dbo.UpdateCalibrationCycle), and
    dbo.DeleteCalibrationCycle retires them with the cycle.

    RemarkTime is the moment the remark points at, in UTC (MBA-1020), to the millisecond: it sits
    on a logger sample. Value is the graph value it points at.

    A save never updates a row: dbo.SaveCalibrationCycleGraphRemarks soft-deletes the set it
    replaces and inserts the new one, so the history of a cycle's remarks is kept.
*/
IF OBJECT_ID('dbo.CalibrationCycleGraphRemarks', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationCycleGraphRemarks
    (
        CalibrationCycleGraphRemarkId INT IDENTITY(1,1) NOT NULL,
        OrderDetailsItemId            INT               NOT NULL,
        CalibrationCycleStartDate     DATETIME2(0)      NOT NULL,
        RemarkTime                    DATETIME2(3)      NOT NULL,
        RemarkValue                   DECIMAL(18,6)     NULL,
        RemarkText                    NVARCHAR(1000)    NOT NULL,
        IsDeleted                     BIT               NOT NULL
            CONSTRAINT DF_CalibrationCycleGraphRemarks_IsDeleted DEFAULT (0),
        CreatedDate                   DATETIME2(0)      NOT NULL
            CONSTRAINT DF_CalibrationCycleGraphRemarks_CreatedDate DEFAULT (SYSUTCDATETIME()),
        CreatedByUserId               INT               NULL,
        UpdatedDate                   DATETIME2(0)      NULL,
        UpdateUserID                  INT               NULL,

        CONSTRAINT PK_CalibrationCycleGraphRemarks PRIMARY KEY CLUSTERED (CalibrationCycleGraphRemarkId),
        CONSTRAINT FK_CalibrationCycleGraphRemarks_CalibrationCycles
            FOREIGN KEY (OrderDetailsItemId, CalibrationCycleStartDate)
            REFERENCES dbo.CalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate),
        CONSTRAINT CK_CalibrationCycleGraphRemarks_Text CHECK (LEN(RemarkText) > 0)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_CalibrationCycleGraphRemarks_Cycle'
                                         AND object_id = OBJECT_ID('dbo.CalibrationCycleGraphRemarks'))
CREATE NONCLUSTERED INDEX IX_CalibrationCycleGraphRemarks_Cycle
    ON dbo.CalibrationCycleGraphRemarks (OrderDetailsItemId, CalibrationCycleStartDate)
    WHERE IsDeleted = 0;
GO
