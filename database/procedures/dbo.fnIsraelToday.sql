SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnIsraelToday                                                                   MBA-1020
    ---------------------------------------------------------------------------------------------
    Today's date in Israel, whatever zone the SQL Server runs in.

    Replaces CAST(GETDATE() AS DATE) wherever "today" means the lab's calendar day: due and expired
    calibrations, the work plan, assignment days, default calibration dates. Between 00:00 and
    02:00/03:00 Israel time, the UTC date is still yesterday, so CAST(SYSUTCDATETIME() AS DATE) would be
    wrong there.

    Compare it with calendar-date columns (DATE). To compare a day with a UTC moment column, take the
    day's UTC bounds from dbo.fnIsraelDayUtc.

    Read it once into a variable (see dbo.fnIsraelNow): DECLARE @Today DATE = dbo.fnIsraelToday();
*/
CREATE OR ALTER FUNCTION dbo.fnIsraelToday()
RETURNS DATE
AS
BEGIN
    RETURN CAST(SYSUTCDATETIME() AT TIME ZONE 'UTC' AT TIME ZONE 'Israel Standard Time' AS DATE);
END;
GO
