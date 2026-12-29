SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnIsraelNow                                                                     MBA-1020
    ---------------------------------------------------------------------------------------------
    The current Israel wall-clock time, whatever zone the SQL Server runs in.

    MBA-1020 moves the product to UTC: every moment is stored with SYSUTCDATETIME(), and GETDATE(),
    SYSDATETIME() and CURRENT_TIMESTAMP are no longer used, because they return the server's zone. On
    2026-12-29 that zone was Jerusalem on all four servers (STAGE/PROD on AWS, MABA-PRIORITY,
    PRIORITY-TEST), but nothing may depend on it.

    Use this only where a person's local time is meant: a value shown or sent to someone, or compared
    with a local value from outside (Priority, the stations). For "today", use dbo.fnIsraelToday().

    A scalar function that reads the clock is not inlined, so it runs once per row inside a query.
    Read it once into a variable at the top of the procedure:
        DECLARE @Now DATETIME2(3) = dbo.fnIsraelNow();
*/
CREATE OR ALTER FUNCTION dbo.fnIsraelNow()
RETURNS DATETIME2(3)
AS
BEGIN
    RETURN CAST(SYSUTCDATETIME() AT TIME ZONE 'UTC' AT TIME ZONE 'Israel Standard Time' AS DATETIME2(3));
END;
GO
