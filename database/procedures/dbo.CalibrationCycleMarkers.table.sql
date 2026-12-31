/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index on dbo.CalibrationCycleMarkers needs them, and so does every
   procedure that writes the table, which keeps the settings it was created with. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.CalibrationCycleMarkers                                                            MBA-983
    ---------------------------------------------------------------------------------------------
    The markers a calibrator placed on one chamber cycle's graph, with the results each one gives.
    Until MBA-983 the markers lived only in the browser: after a reload a saved cycle had none, so
    nothing that depends on them - the per-type results on the Summary screen and in the report -
    could be shown again (Jira 38416).

    What a marker belongs to
    ------------------------
    One cycle, by the key of dbo.CalibrationCycles: (OrderDetailsItemId, CalibrationCycleStartDate).
    Cycles have no id. Changing a cycle's start time copies the cycle to the new key and soft-deletes
    the old row, so dbo.MoveCalibrationCycleMarkers carries the markers along in the same
    transaction, and dbo.DeleteCalibrationCycle retires them with the cycle.

    At most one live Calibration marker per cycle: the filtered unique index below. Every other type
    may appear any number of times - a door can be opened twice in one cycle (Nofar, 38499, after
    talking with the senior calibrators; it replaces 38474's "at most one of each type").

    The marker types and their lines (Nofar, MBA-983 description, 38474 and 38499)
    -------------------------------------------------------------------------------
        Calibration    2 lines  results from line 1 to line 2; one per cycle
        Stabilization  2 lines  results from line 1 to line 2
        DoorOpening    3 lines  1 = event starts, 2 = event ends, 3 = chamber stable again;
                                results from line 2 to line 3 (the recovery). The event length,
                                line 1 to line 2, comes from the stored times.
        PowerFailure   3 lines  the same lines as DoorOpening; results from line 2 to line 3
        General        1 or 2   one line: a visual mark only, no results;
                                two lines: results from line 1 to line 2
    PeakMode (Overshoot = the highest reading, Undershoot = the lowest) can be chosen on every
    marker with a results range except Calibration: Stabilization, DoorOpening, PowerFailure and a
    two-line General (38499).
    The lines of a marker are strictly in time order. Across markers, a Stabilization end may be at
    the Calibration start but not after it, and two markers of one type may not sit on the same
    lines (a double-submitted marker would count twice in the results); those rules need two rows,
    so dbo.SaveCalibrationCycleMarkers checks them.

    Times are the station's wall-clock time, as dbo.CalibrationCycles stores the cycle's, to the
    millisecond: a marker sits on a logger sample, and samples come faster than once a second.

    Why the results are stored
    --------------------------
    The graph's readings are in the browser only while the session that read them is open. After a
    reload they are gone - the reason the cycle's point values are saved too (MBA-1008). So the app
    sends each marker's Min, Max and Average with it, calculated from the readings between its lines,
    and the Summary screen and the report print those. Duration is not stored: it is the difference
    between two of the stored times. The Secondary* results are the second measured value (RH) of a
    Temperature + RH cycle (MBA-800); NULL on a cycle that has one value.

    A save never updates a row: it soft-deletes the set it replaces and inserts the new one. Only
    dbo.MoveCalibrationCycleMarkers changes a live row, and only its CalibrationCycleStartDate.
*/
IF OBJECT_ID('dbo.CalibrationCycleMarkers', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationCycleMarkers
    (
        CalibrationCycleMarkerId  INT IDENTITY(1,1) NOT NULL,
        OrderDetailsItemId        INT               NOT NULL,
        CalibrationCycleStartDate DATETIME2(0)      NOT NULL,
        MarkerType                NVARCHAR(20)      NOT NULL,
        Time1                     DATETIME2(3)      NOT NULL,
        Time2                     DATETIME2(3)      NULL,
        Time3                     DATETIME2(3)      NULL,
        PeakMode                  NVARCHAR(10)      NULL,
        MinValue                  DECIMAL(18,6)     NULL,
        MaxValue                  DECIMAL(18,6)     NULL,
        AverageValue              DECIMAL(18,6)     NULL,
        SecondaryMinValue         DECIMAL(18,6)     NULL,
        SecondaryMaxValue         DECIMAL(18,6)     NULL,
        SecondaryAverageValue     DECIMAL(18,6)     NULL,
        IsDeleted                 BIT               NOT NULL
            CONSTRAINT DF_CalibrationCycleMarkers_IsDeleted DEFAULT (0),
        CreatedDate               DATETIME2(0)      NOT NULL
            CONSTRAINT DF_CalibrationCycleMarkers_CreatedDate DEFAULT (SYSUTCDATETIME()),
        CreatedByUserId           INT               NULL,
        UpdatedDate               DATETIME2(0)      NULL,
        UpdateUserID              INT               NULL,

        CONSTRAINT PK_CalibrationCycleMarkers PRIMARY KEY CLUSTERED (CalibrationCycleMarkerId),
        CONSTRAINT FK_CalibrationCycleMarkers_CalibrationCycles
            FOREIGN KEY (OrderDetailsItemId, CalibrationCycleStartDate)
            REFERENCES dbo.CalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate),
        CONSTRAINT CK_CalibrationCycleMarkers_MarkerType CHECK
            (MarkerType IN (N'Calibration', N'Stabilization', N'DoorOpening', N'PowerFailure', N'General')),
        /* how many lines each type has */
        CONSTRAINT CK_CalibrationCycleMarkers_Lines CHECK
            (   (MarkerType IN (N'Calibration', N'Stabilization') AND Time2 IS NOT NULL AND Time3 IS NULL)
             OR (MarkerType IN (N'DoorOpening', N'PowerFailure')  AND Time2 IS NOT NULL AND Time3 IS NOT NULL)
             OR (MarkerType = N'General'                          AND Time3 IS NULL)),
        CONSTRAINT CK_CalibrationCycleMarkers_TimeOrder CHECK
            ((Time2 IS NULL OR Time1 < Time2) AND (Time3 IS NULL OR Time2 < Time3)),
        /* on every marker with a results range except Calibration (38499) */
        CONSTRAINT CK_CalibrationCycleMarkers_PeakMode_38499 CHECK
            (   PeakMode IS NULL
             OR (    PeakMode IN (N'Overshoot', N'Undershoot')
                 AND (   MarkerType IN (N'Stabilization', N'DoorOpening', N'PowerFailure')
                      OR (MarkerType = N'General' AND Time2 IS NOT NULL)))),
        /* a one-line General marker is a visual mark only */
        CONSTRAINT CK_CalibrationCycleMarkers_OneLineGeneralHasNoResults CHECK
            (   MarkerType <> N'General'
             OR Time2 IS NOT NULL
             OR (    MinValue IS NULL AND MaxValue IS NULL AND AverageValue IS NULL
                 AND SecondaryMinValue IS NULL AND SecondaryMaxValue IS NULL AND SecondaryAverageValue IS NULL)),
        CONSTRAINT CK_CalibrationCycleMarkers_MinMax CHECK
            (    (MinValue IS NULL OR MaxValue IS NULL OR MinValue <= MaxValue)
             AND (SecondaryMinValue IS NULL OR SecondaryMaxValue IS NULL OR SecondaryMinValue <= SecondaryMaxValue))
    );
END
GO

/* one live Calibration marker per cycle (38499: the only type limited to one). Created before the
   old per-type index is dropped, so the table is never without a uniqueness guard, even when a run
   stops part-way (review of #81); the two can coexist, the new one being looser. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_CalibrationCycleMarkers_OneCalibration'
                                         AND object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
CREATE UNIQUE NONCLUSTERED INDEX UX_CalibrationCycleMarkers_OneCalibration
    ON dbo.CalibrationCycleMarkers (OrderDetailsItemId, CalibrationCycleStartDate)
    WHERE IsDeleted = 0 AND MarkerType = N'Calibration';
GO

/* Upgrade of a table created before 38499 (STAGE and PROD, 2026-11-25 / 2026-11-29): it allowed
   one live marker of each type per cycle, PeakMode on Stabilization only and no results on any
   General marker. Each step runs only when the old object is there, so the file can be replayed on
   either server and on a fresh database, where the CREATE above already has the new rules. The new
   rules are looser than the old, so every existing row satisfies them. The new rules have new
   names, so an old object is found by its name alone, never by reading its definition. */
IF EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_CalibrationCycleMarkers_CycleType'
                                     AND object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
    DROP INDEX UX_CalibrationCycleMarkers_CycleType ON dbo.CalibrationCycleMarkers;
GO
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_CalibrationCycleMarkers_GeneralHasNoResults'
                                               AND parent_object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
    ALTER TABLE dbo.CalibrationCycleMarkers DROP CONSTRAINT CK_CalibrationCycleMarkers_GeneralHasNoResults;
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_CalibrationCycleMarkers_OneLineGeneralHasNoResults'
                                                   AND parent_object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
    ALTER TABLE dbo.CalibrationCycleMarkers WITH CHECK
    ADD CONSTRAINT CK_CalibrationCycleMarkers_OneLineGeneralHasNoResults CHECK
        (   MarkerType <> N'General'
         OR Time2 IS NOT NULL
         OR (    MinValue IS NULL AND MaxValue IS NULL AND AverageValue IS NULL
             AND SecondaryMinValue IS NULL AND SecondaryMaxValue IS NULL AND SecondaryAverageValue IS NULL));
GO
/* the old PeakMode rule (Stabilization only) */
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_CalibrationCycleMarkers_PeakMode'
                                               AND parent_object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
    ALTER TABLE dbo.CalibrationCycleMarkers DROP CONSTRAINT CK_CalibrationCycleMarkers_PeakMode;
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_CalibrationCycleMarkers_PeakMode_38499'
                                                   AND parent_object_id = OBJECT_ID('dbo.CalibrationCycleMarkers'))
    ALTER TABLE dbo.CalibrationCycleMarkers WITH CHECK
    ADD CONSTRAINT CK_CalibrationCycleMarkers_PeakMode_38499 CHECK
        (   PeakMode IS NULL
         OR (    PeakMode IN (N'Overshoot', N'Undershoot')
             AND (   MarkerType IN (N'Stabilization', N'DoorOpening', N'PowerFailure')
                  OR (MarkerType = N'General' AND Time2 IS NOT NULL))));
GO
