SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnIsraelDayUtc                                                                  MBA-1020
    ---------------------------------------------------------------------------------------------
    The UTC bounds of one Israel calendar day: FromUtc inclusive, ToUtc exclusive. Lets a query ask
    "what happened on day X / today / in the last 7 days" of a UTC moment column without converting the
    column, so an index on it is still used:

        SELECT ... FROM dbo.T AS t
        CROSS APPLY dbo.fnIsraelDayUtc(@Day) AS d
        WHERE t.CreatedDate >= d.FromUtc AND t.CreatedDate < d.ToUtc;

    For a range of days, take FromUtc of the first day and ToUtc of the last.
    Israel changes its clocks at 02:00, never at midnight, so midnight always exists exactly once and a
    day is 23, 24 or 25 hours long.
*/
CREATE OR ALTER FUNCTION dbo.fnIsraelDayUtc(@Day DATE)
RETURNS TABLE
AS
RETURN
(
    SELECT FromUtc = CAST(SWITCHOFFSET(CAST(@Day AS DATETIME2(7)) AT TIME ZONE 'Israel Standard Time', '+00:00') AS DATETIME2(7)),
           ToUtc   = CAST(SWITCHOFFSET(CAST(DATEADD(DAY, 1, @Day) AS DATETIME2(7)) AT TIME ZONE 'Israel Standard Time', '+00:00') AS DATETIME2(7))
);
GO
