SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnPriorityMinutesToUtc                                                          MBA-1020
    ---------------------------------------------------------------------------------------------
    A Priority moment (integer minutes since 1988-01-01, Israel local time) as a UTC DATETIME2.

    Priority stores local time and cannot be changed, so every moment read from it is converted here on
    the way in (status log CDATE/UDATE, device UDATE, ...). For a Priority value that is a calendar date
    (a due date, a document date), use dbo.fnPriorityMinutesToDate instead: a date is never shifted.

    Replaces the DATEADD(MINUTE, x, @Epoch) copies in each procedure.
      - NULL or 0 (Priority's "none") -> NULL.
      - 3000-12-31 and later is Priority's "never" sentinel, not a moment: returned unconverted, so it
        still reads as the sentinel.
      - Clock-change hours follow dbo.fnIsraelToUtc.
*/
CREATE OR ALTER FUNCTION dbo.fnPriorityMinutesToUtc(@Minutes BIGINT)
RETURNS DATETIME2(0)
AS
BEGIN
    IF @Minutes IS NULL OR @Minutes = 0 RETURN NULL;
    DECLARE @Local DATETIME2(0) = DATEADD(MINUTE, @Minutes, CAST('19880101' AS DATETIME2(0)));
    IF @Local >= '30001231' RETURN @Local;
    RETURN CAST(SWITCHOFFSET(@Local AT TIME ZONE 'Israel Standard Time', '+00:00') AS DATETIME2(0));
END;
GO
