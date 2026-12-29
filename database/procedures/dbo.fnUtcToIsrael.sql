SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnUtcToIsrael                                                                   MBA-1020
    ---------------------------------------------------------------------------------------------
    A UTC moment as Israel wall-clock time. Used only where a stored moment leaves the system for
    something that expects local time: Priority (through dbo.fnUtcToPriorityMinutes), text built for a
    person inside SQL, and grouping moments by the Israel day.

    The app does its own conversion for display; procedures return UTC to it.

    NULL in, NULL out.
*/
CREATE OR ALTER FUNCTION dbo.fnUtcToIsrael(@Utc DATETIME2(7))
RETURNS DATETIME2(7)
AS
BEGIN
    RETURN CAST(@Utc AT TIME ZONE 'UTC' AT TIME ZONE 'Israel Standard Time' AS DATETIME2(7));
END;
GO
