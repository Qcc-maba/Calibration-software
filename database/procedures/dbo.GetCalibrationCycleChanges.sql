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
    on it by (OrderDetailsItemId, CalibrationCycleStartDate): its markers, its remarks and its
    measurement points, live or soft-deleted (a save soft-deletes the set it replaces, which stamps
    UpdatedDate, and inserts the new one). Measurement points name it CreateDate.

    The writers stamp these columns with GETDATE(), the server's local time: Israel on STAGE and
    PROD (CURRENT_TIMEZONE_ID() = 'Israel Standard Time', UTC+2 or UTC+3), UTC in a local Docker
    copy. The journal's times are UTC, so the date is converted from the server's own zone with
    AT TIME ZONE, daylight saving included, and returned as text in ISO 8601 with a Z
    ('yyyy-mm-ddThh:mi:ss.mmmZ', style 127; no fraction when it is zero): a DATETIME2 handed to the
    app's driver is read as UTC whatever it holds.

    The hour that repeats when daylight saving ends (Israel: 01:00-02:00 on the last Sunday of
    October) cannot be told apart in a local stamp, and AT TIME ZONE reads it as the first pass.
    Such a stamp is returned as the second pass, the later instant, so a save made then still counts
    as later than the journal: the database wins rather than an older snapshot being offered over it.
    (Writing the stamps in UTC would remove the guess; that is every writer's change, not this one.)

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

    DECLARE @ServerZone SYSNAME = CURRENT_TIMEZONE_ID();

    SELECT c.CycleUid,
           c.IsDeleted,
           LastChangedUtc = CONVERT(VARCHAR(33),
               CASE WHEN CAST(later.Zoned AS DATETIME2(3)) = zoned.Local THEN later.Zoned ELSE zoned.Zoned END
                   AT TIME ZONE 'UTC', 127)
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
    /* the stamp in the server's zone (a repeated hour reads as its first pass) */
    CROSS APPLY (
        SELECT Local = CAST(changed.LastChanged AS DATETIME2(3)),
               Zoned = CAST(changed.LastChanged AS DATETIME2(3)) AT TIME ZONE @ServerZone
    ) AS zoned
    /* an hour later: the same wall-clock time only when the stamp is in the repeated hour */
    CROSS APPLY (SELECT Zoned = DATEADD(HOUR, 1, zoned.Zoned) AT TIME ZONE @ServerZone) AS later
    WHERE c.OrderDetailsItemId = @OrderDetailsItemId
    ORDER BY c.CalibrationCycleStartDate, c.CycleUid;
END;
GO
