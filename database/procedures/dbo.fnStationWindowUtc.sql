SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnStationWindowUtc                                                        MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    MBA-1020: no longer called. Cycle and marker times are stored in UTC, so a window needs no
    conversion. Kept for one release so a rollback of the procedures still finds it; drop it after.

    A window kept in the stations' wall-clock time (a calibration cycle: start and end) as UTC, so it can
    be matched with dbo.CalibrationSamples.ScanTimeUtc. Stations, and the cycles they keep, run on Israel
    time whatever zone the SQL Server runs in, so the zone is fixed.

    The hour that repeats when the clocks go back (review of Calibration-software #131): AT TIME ZONE reads
    a time in it as its first pass. A window must hold both passes at its edges, so
      - an ambiguous START is its first pass (the earlier instant), as AT TIME ZONE gives it;
      - an ambiguous END is its second pass (the later instant): an hour after the first pass, which reads
        back as the same wall-clock time only inside the repeated hour.
*/
CREATE OR ALTER FUNCTION dbo.fnStationWindowUtc
(
    @WindowStart DATETIME2(3),
    @WindowEnd   DATETIME2(3)
)
RETURNS TABLE
AS
RETURN
(
    SELECT FromUtc = CAST(SWITCHOFFSET(s.Zoned, '+00:00') AS DATETIME2(3)),
           ToUtc   = CAST(SWITCHOFFSET(CASE WHEN CAST(e.Later AT TIME ZONE 'Israel Standard Time' AS DATETIME2(3)) = @WindowEnd
                                            THEN e.Later ELSE e.Zoned END, '+00:00') AS DATETIME2(3))
    FROM (SELECT Zoned = @WindowStart AT TIME ZONE 'Israel Standard Time') AS s
    CROSS APPLY (SELECT Zoned = z.Zoned, Later = DATEADD(HOUR, 1, z.Zoned)
                 FROM (SELECT Zoned = @WindowEnd AT TIME ZONE 'Israel Standard Time') AS z) AS e
);
GO
