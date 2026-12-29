SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnIsraelToUtc                                                                   MBA-1020
    ---------------------------------------------------------------------------------------------
    An Israel wall-clock time as UTC. Used where a local time arrives from outside (Priority, kyulan,
    MABA2000, a person typing a time) and is stored as a UTC moment, and by the one-off conversion of the
    existing local columns (database/data/Convert-LocalTimesToUtc.sql).

    Clock changes, as AT TIME ZONE resolves them (measured on PROD 2026-12-29):
      - the hour that repeats when the clocks go back is read as its first pass (+03:00):
        2026-10-25 01:30 -> 2026-10-24 22:30 UTC. The second pass cannot be told apart; accepted.
      - a time inside the hour skipped when the clocks go forward is moved forward an hour:
        2027-03-26 02:30 -> read as 03:30 +03:00 -> 2027-03-26 00:30 UTC.
    dbo.fnStationWindowUtc keeps its own rule for window ends; this function is for single moments.

    NULL in, NULL out.
*/
CREATE OR ALTER FUNCTION dbo.fnIsraelToUtc(@Local DATETIME2(7))
RETURNS DATETIME2(7)
AS
BEGIN
    RETURN CAST(SWITCHOFFSET(@Local AT TIME ZONE 'Israel Standard Time', '+00:00') AS DATETIME2(7));
END;
GO
