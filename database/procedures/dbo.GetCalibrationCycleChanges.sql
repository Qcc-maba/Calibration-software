/*
    dbo.GetCalibrationCycleChanges                                                        MBA-1012
    ---------------------------------------------------------------------------------------------
    When each cycle of one order line last changed in the database, deleted cycles included: one
    row per cycle (CycleUid is unique on dbo.CalibrationCycles).

    Why: after a browser crash on a station, the wizard offers to continue each cycle from the
    station journal (5d-2c), unless the database changed after the journal's snapshot - someone
    saved the cycle later, on this PC or another. A cycle deleted in the database is never offered
    back, so deleted rows are returned too.

    LastChangedUtc is the latest Created/Updated date of the cycle's row and of the rows that hang
    on it by (OrderDetailsItemId, CalibrationCycleStartDate): its markers, its special calculations
    (MBA-502), its remarks and its measurement points, live or soft-deleted (a save soft-deletes the set it replaces, which stamps
    UpdatedDate, and inserts the new one). Measurement points name it CreateDate.

    MBA-1020: every writer stamps these columns in UTC (SYSUTCDATETIME), and the existing rows were
    converted, so the latest stamp is returned as it is, as text in ISO 8601 with a Z
    ('yyyy-mm-ddThh:mi:ss.mmmZ', style 127; no fraction when it is zero). The conversion from the
    server's own zone, and the guess it needed in the hour that repeats when the clocks go back, are
    gone.

    Limits, known and accepted:
    - A cycle's id can leave the table without a deleted row: AddCalibrationCycle revives a
      soft-deleted row at the same start under a new CycleUid, and the app's move writes the moving
      cycle's id over a revived row. The old id is then simply missing here. The app does not offer
      such a cycle back as new: a journal cycle that was saved (it has a saved start), or that has
      the start second of a cycle the page has, is not new.
    - Markers and remarks are matched through filtered indexes only (IsDeleted = 0), and this reads
      deleted rows too, so both are scanned per cycle. The tables are small and this runs once per
      device when a station page loads; add an unfiltered index on (OrderDetailsItemId,
      CalibrationCycleStartDate) if that changes.
*/
CREATE OR ALTER PROCEDURE dbo.GetCalibrationCycleChanges
    @OrderDetailsItemId INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT c.CycleUid,
           c.IsDeleted,
           LastChangedUtc = CONVERT(VARCHAR(33), CAST(changed.LastChanged AS DATETIME2(3)) AT TIME ZONE 'UTC', 127)
    FROM dbo.CalibrationCycles AS c
    CROSS APPLY (
        SELECT LastChanged = MAX(d.Changed)
        FROM (VALUES
            (c.CreatedDate),
            (c.UpdatedDate),
            ((SELECT MAX(x.Changed)
              FROM dbo.CalibrationCycleMarkers AS m
              CROSS APPLY (VALUES (m.CreatedDate), (m.UpdatedDate)) AS x (Changed)
              WHERE m.OrderDetailsItemId = c.OrderDetailsItemId
                AND m.CalibrationCycleStartDate = c.CalibrationCycleStartDate)),
            ((SELECT MAX(x.Changed)
              FROM dbo.CalibrationCycleSpecialCalculations AS s
              CROSS APPLY (VALUES (s.CreatedDate), (s.UpdatedDate)) AS x (Changed)
              WHERE s.OrderDetailsItemId = c.OrderDetailsItemId
                AND s.CalibrationCycleStartDate = c.CalibrationCycleStartDate)),
            ((SELECT MAX(x.Changed)
              FROM dbo.CalibrationRemarks AS r
              CROSS APPLY (VALUES (r.CreatedDate), (r.UpdatedDate)) AS x (Changed)
              WHERE r.OrderDetailsItemId = c.OrderDetailsItemId
                AND r.CalibrationCycleStartDate = c.CalibrationCycleStartDate)),
            ((SELECT MAX(x.Changed)
              FROM dbo.MeasurmentPointsToCalibrationCycles AS p
              CROSS APPLY (VALUES (p.CreateDate), (p.UpdatedDate)) AS x (Changed)
              WHERE p.OrderDetailsItemId = c.OrderDetailsItemId
                AND p.CalibrationCycleStartDate = c.CalibrationCycleStartDate))
        ) AS d (Changed)
    ) AS changed
    WHERE c.OrderDetailsItemId = @OrderDetailsItemId
    ORDER BY c.CalibrationCycleStartDate, c.CycleUid;
END;
GO
