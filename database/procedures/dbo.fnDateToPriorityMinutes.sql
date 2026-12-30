SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnDateToPriorityMinutes                                                         MBA-1020
    ---------------------------------------------------------------------------------------------
    A calendar date as Priority stores a day: minutes since 1988-01-01 at that day's midnight, with
    no zone conversion. Used on the way out for values that are days, not moments - the
    NEXTCALIBDATE that dbo.SendPriorityStatusOutbox sends from OrderDetailsItems.NextCalibrationDate.
    A moment goes through dbo.fnUtcToPriorityMinutes instead.

    The inverse of dbo.fnPriorityMinutesToDate for a value at midnight. NULL in, NULL out; a caller
    that must send Priority's "none" writes ISNULL(..., 0).
*/
CREATE OR ALTER FUNCTION dbo.fnDateToPriorityMinutes(@Day DATE)
RETURNS INT
AS
BEGIN
    IF @Day IS NULL RETURN NULL;
    RETURN DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)), CAST(@Day AS DATETIME2(0)));
END;
GO
