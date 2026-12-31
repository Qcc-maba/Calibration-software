SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnUtcToPriorityMinutes                                                          MBA-1020
    ---------------------------------------------------------------------------------------------
    A UTC moment as Priority stores it: integer minutes since 1988-01-01 in Israel local time. Used on
    the way out (dbo.SendPriorityStatusOutbox writes CDATE from PriorityStatusOutbox.EventAt), so Priority
    keeps receiving local time like the lab's MABA2000 rows.

    Seconds are dropped, as Priority has none. NULL in, NULL out; a caller that must send Priority's
    "none" writes ISNULL(..., 0).

    Round trip: dbo.fnPriorityMinutesToUtc(dbo.fnUtcToPriorityMinutes(x)) = x to the minute, except in the
    hour that repeats when the clocks go back, where the second pass comes back as the first.
*/
CREATE OR ALTER FUNCTION dbo.fnUtcToPriorityMinutes(@Utc DATETIME2(7))
RETURNS INT
AS
BEGIN
    IF @Utc IS NULL RETURN NULL;
    RETURN DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)),
                    CAST(@Utc AT TIME ZONE 'UTC' AT TIME ZONE 'Israel Standard Time' AS DATETIME2(7)));  /* DATEDIFF counts minute boundaries: seconds are truncated, never rounded */
END;
GO
