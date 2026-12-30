SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.GetCalibrationManualReadings                                                     MBA-1132
    ---------------------------------------------------------------------------------------------
    Every reading of one order line's manual chamber calibration that stands (not deleted), oldest
    first - the readings the calibrator typed, as dbo.SaveCalibrationManualReadings copied them from
    the station (dbo.CalibrationManualReadings).

    Why (Nofar, Jira 39462): until now a manual line's readings came back to the page only from the
    station's journal, so on any other computer (the report approver at the office), or on the
    station once its journal no longer holds them, Summary and Report had nothing to calculate from.
    The typed readings are few - one per cycle is enough - so the page reads them all from here and
    rebuilds the line's graph from them, as it does from the journal.

    Times come back as text, on purpose (see dbo.GetCalibrationCycleMarkers): a DATETIME2 handed to
    the app's driver is read as UTC and shifted by the browser's offset.
      ReadingTimeLocal  the station's wall clock, 'yyyy-mm-ddThh:mi:ss' - the journal's own format,
                        as the graph and the cycles read it.
      ReadingTimeUtc    its instant, ISO 8601 with Z.
      ChangedUtc        when the version this row holds was made on the station, ISO 8601 with Z,
                        always with milliseconds ('yyyy-mm-ddThh:mi:ss.fffZ'), so the text has one
                        width and sorts as the instant does (review of #183: style 126 drops a zero
                        fraction, and '...01Z' sorts after '...01.250Z').

    No SQL procedure calls it: the app's tRPC staffProcedure devices.getCalibrationManualReadings
    authorizes the caller (as for dbo.GetCalibrationCycleMarkers). The procedure reads one line and
    writes nothing. A line with no readings returns no rows.
*/
CREATE OR ALTER PROCEDURE dbo.GetCalibrationManualReadings
    @OrderDetailsItemId INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT r.ReadingId,
           r.MasterMabaId,
           r.Channel,
           r.PointName,
           ReadingTimeLocal = CONVERT(VARCHAR(19), r.ReadingTimeLocal, 126),
           ReadingTimeUtc   = CONVERT(VARCHAR(19), r.ReadingTimeUtc, 126) + 'Z',
           r.RawValue,
           r.Value,
           r.Correction,
           r.Units,
           r.SessionId,
           r.Seq,
           ChangedUtc       = REPLACE(CONVERT(CHAR(23), CAST(r.ChangedUtc AS DATETIME2(3)), 121), ' ', 'T') + 'Z'
    FROM dbo.CalibrationManualReadings AS r
    WHERE r.OrderDetailsItemId = @OrderDetailsItemId
      AND r.IsDeleted = 0
    /* the reading id breaks ties: two positions read at the same moment */
    ORDER BY r.ReadingTimeUtc, r.ReadingId;
END;
GO
