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
               CAST(changed.LastChanged AS DATETIME2(3)) AT TIME ZONE @ServerZone AT TIME ZONE 'UTC', 127)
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
    WHERE c.OrderDetailsItemId = @OrderDetailsItemId
    ORDER BY c.CalibrationCycleStartDate, c.CycleUid;
END;
GO
