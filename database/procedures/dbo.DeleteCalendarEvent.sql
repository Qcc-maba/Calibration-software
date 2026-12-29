-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 21/03/2025
-- Description:	This SP should delete a calendar event.
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-190
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[DeleteCalendarEvent]
@CalendarEventId INT
/*
EXEC dbo.DeleteCalendarEvent  @CalendarEventId = 1
*/

AS

BEGIN

IF NOT EXISTS
(
SELECT 1 
FROM [dbo].[CalendarEvents]
WHERE CalendarEventId = @CalendarEventId
)
THROW 51000, 'Calendar even don''t exist .', 1;

UPDATE [dbo].[CalendarEvents]
SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME()
WHERE CalendarEventId = @CalendarEventId

END
GO
