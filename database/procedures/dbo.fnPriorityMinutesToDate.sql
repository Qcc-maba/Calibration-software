SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnPriorityMinutesToDate                                                         MBA-1020
    ---------------------------------------------------------------------------------------------
    A Priority value that means a calendar day (minutes since 1988-01-01, Israel local) as a DATE:
    due dates, next-calibration dates, the day a shipment arrived. The day is taken as Priority shows
    it, with no zone conversion; converting it to UTC first would move a value entered near midnight to
    the previous day.

    NULL or 0 (Priority's "none") -> NULL. The 3000-12-31 "never" sentinel comes back as that date.
*/
CREATE OR ALTER FUNCTION dbo.fnPriorityMinutesToDate(@Minutes BIGINT)
RETURNS DATE
AS
BEGIN
    IF @Minutes IS NULL OR @Minutes = 0 RETURN NULL;
    RETURN CAST(DATEADD(MINUTE, @Minutes, CAST('19880101' AS DATETIME2(0))) AS DATE);
END;
GO
