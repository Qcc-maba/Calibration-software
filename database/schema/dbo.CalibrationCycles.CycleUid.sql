/*
    CalibrationCycles.CycleUid - a cycle's own id                                          MBA-1012
    ---------------------------------------------------------------------------------------------
    A cycle had no id: its key is (OrderDetailsItemId, CalibrationCycleStartDate), and moving its
    start copies the row to the new key. The station journal (MBA-1012) records the browser's
    cycle changes, markers and remarks as events, and those must name the cycle by something that
    survives a move, a save and a reload on another PC. The app used to make up a different id on
    every load (cycle-<number>-<item>, cycle-<now>-<random>).

    CycleUid is that id. The browser makes it when the cycle is created and sends it to
    dbo.AddCalibrationCycle; dbo.GetCalibrationCycles returns it; the app's move
    (updateCalibrationCycle) gives it to the row at the new key and a fresh one to the old row.

    NOT NULL with DEFAULT NEWID(): adding the column fills every existing row (STAGE 335 rows,
    PROD 22 on 2026-12-10), and any writer that does not send one - an app from before this change,
    the old move, a script - still gets a unique id. Unique across all rows, soft-deleted included:
    a move never leaves two rows with the same id, because the old row gets a fresh one.
*/
IF COL_LENGTH('dbo.CalibrationCycles', 'CycleUid') IS NULL
    ALTER TABLE dbo.CalibrationCycles ADD CycleUid UNIQUEIDENTIFIER NOT NULL
        CONSTRAINT DF_CalibrationCycles_CycleUid DEFAULT NEWID();
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID('dbo.CalibrationCycles') AND name = 'UX_CalibrationCycles_CycleUid')
    CREATE UNIQUE NONCLUSTERED INDEX UX_CalibrationCycles_CycleUid ON dbo.CalibrationCycles (CycleUid);
GO
