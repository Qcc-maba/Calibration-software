-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
-- MBA-1020: CalendarEvents.StartDate/EndDate are UTC moments; the week and its days are Israel days, so each
-- event's days are its Israel days. Casting the UTC value gave an event between 00:00 and 03:00 Israel time
-- the previous day too (found in the browser test: a 01:00 event marked two days in the car dialog).
-- MBA-1020 (PR #177 review): the end is exclusive, so an event ending at Israel midnight does not mark the next
-- day; only company events are loaded and a mandatory one wins over an optional one on the same day; an event
-- that overlaps the week (not only one inside it) marks its days; the week filter compares the UTC columns with
-- the week's UTC bounds (dbo.fnIsraelDayUtc), so no function runs on the columns.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 17/03/2025
-- Description:	This SP should get the day range return a list of all cars with their schedule. The schedule should contain all days of the week with detailed information on car availability for each quarter of the day.
-- JiraLink: https://calibration-maba.atlassian.net/browse/MABA-177
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[GetAllCars]
@StartWeekDate DATE,
@EndWeekDate DATE 

--exec dbo.GetAllCars @StartWeekDate = '2025-03-10', @EndWeekDate = '2025-03-17'

AS
BEGIN


/*Only following cars with statuses should be shown*/
DROP TABLE IF EXISTS #CarStatusesFilter
CREATE TABLE #CarStatusesFilter
(StatusId INT)
INSERT #CarStatusesFilter(StatusId)
SELECT s.StatusId
  FROM [dbo].[Statuses] as s
  JOIN [dbo].[StatusesCategories] as sc ON s.StatusCategoryId = sc.StatusCategoryId
WHERE s.StatusDescriptionENG IN
(
'Available'
) AND sc.StatusDescriptionENG='CarStatus'

/*Get the company events (mandatory and optional) that overlap the week, by Israel day*/
DROP TABLE IF EXISTS #ce
CREATE TABLE #ce
(
[StartDate] DATE,
[EndDate] DATE,
[EventType] NVARCHAR(500) COLLATE Latin1_General_100_CI_AI_SC NOT NULL
)
DECLARE @WeekFromUtc DATETIME2(7) = (SELECT FromUtc FROM dbo.fnIsraelDayUtc(@StartWeekDate)),
        @WeekToUtc   DATETIME2(7) = (SELECT ToUtc   FROM dbo.fnIsraelDayUtc(@EndWeekDate));

INSERT #ce([StartDate],[EndDate],[EventType])
SELECT 
CAST(dbo.fnUtcToIsrael(ce.[StartDate]) AS DATE) as [StartDate]  /* MBA-1020: the Israel day */
/* the end is exclusive: an event ending at 00:00 belongs to the day before */
,CAST(dbo.fnUtcToIsrael(CASE WHEN ce.[EndDate] > ce.[StartDate] THEN DATEADD(SECOND, -1, ce.[EndDate]) ELSE ce.[EndDate] END) AS DATE) as [EndDate]
,s.StatusDescriptionENG
FROM [dbo].[CalendarEvents] as ce
JOIN [dbo].[Statuses] as s ON ce.EventTypeId = s.StatusId
AND ce.IsDeleted = 0
AND s.StatusDescriptionENG IN (N'CompanyEventMandatory', N'CompanyEventOptional')
/* overlaps the week: starts before the week ends and ends after it starts (end exclusive) */
AND ce.[StartDate] < @WeekToUtc
AND (ce.[EndDate] > @WeekFromUtc OR (ce.[EndDate] = ce.[StartDate] AND ce.[StartDate] >= @WeekFromUtc))

/*Prepare list of cars with defined dates*/
DROP TABLE IF EXISTS #DateRange
CREATE TABLE #DateRange
(
ID INT NOT NULL,
MabaNumber INT NULL,
Model NVARCHAR(50) COLLATE Latin1_General_100_CI_AI_SC NOT NULL,
LicenseNumber NVARCHAR(50) COLLATE Latin1_General_100_CI_AI_SC NOT NULL,
Seats TINYINT NOT NULL,
DayDate DATE NOT NULL,
CarStatusId INT
)
;WITH cte
AS
(
SELECT 1 as d
UNION ALL 
SELECT d + 1 FROM cte
WHERE d < 7
)
INSERT #DateRange (ID,MabaNumber,Model,LicenseNumber,Seats,DayDate,CarStatusId)
SELECT 
    c.CarId,
	c.MabaNumber,
	c.Model,
	c.LicenseNumber,
	c.Seats,
	DATEADD(DAY,dt.d-1,@StartWeekDate) as Weekdaydt,
	c.CarStatusId
FROM cte as dt
CROSS JOIN [dbo].[Cars] as c
WHERE DATEADD(DAY,d-1,@StartWeekDate) <= @EndWeekDate AND c.IsDeleted = 0
--AND c.CarStatusId IN (SELECT StatusId FROM #CarStatusesFilter)

;WITH CarDownTime
AS
(
SELECT 
	ct.[CarId],
	ct.[TreatmentStartDate],
	ct.[TreatmentEndDate],
	s.StatusDescriptionENG,
	s.StatusDescriptionHEB
FROM [dbo].[CarDowntimePeriodHistory] as ct
JOIN [dbo].[Statuses] as s ON ct.StatusId = s.StatusId
WHERE ct.IsDeleted = 0 AND @StartWeekDate <= ct.[TreatmentEndDate] AND  @EndWeekDate >=ct.[TreatmentStartDate]
)
SELECT dr.ID as CarId,
	dr.MabaNumber,
	dr.Model,
	dr.LicenseNumber,
	dr.Seats,
	dr.DayDate,
	wp.OrderNumber,
	cto.AssignDate,
	cto.AssignQuater0,
	cto.AssignQuater1,
	cto.AssignQuater2,
	cto.AssignQuater3,
	COALESCE(cdnt.StatusDescriptionENG,s.StatusDescriptionENG) as CarStatusENG,
	COALESCE(cdnt.StatusDescriptionHEB,s.StatusDescriptionHEB) as CarStatusHEB,
	CASE 
		WHEN ce.EventType = 'CompanyEventMandatory' THEN 1 
		WHEN ce.EventType = 'CompanyEventOptional' THEN 2
		ELSE 0		
	END
	as IsCompanyEventMandatory
FROM #DateRange as dr
LEFT JOIN [dbo].[CarsToOrder] as cto ON dr.ID = cto.CarId AND dr.DayDate = cto.AssignDate AND cto.IsDeleted = 0
LEFT JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderWorkPlanId = cto.OrderWorkPlanId  AND wp.IsCancelled = 0
LEFT JOIN [dbo].[Statuses] as s ON s.StatusId = dr.CarStatusId
OUTER APPLY
(
SELECT TOP 1 [EventType]
FROM #ce as ce
WHERE ce.[StartDate] <= dr.DayDate AND ce.[EndDate] >= dr.DayDate 
ORDER BY CASE WHEN ce.[EventType] = 'CompanyEventMandatory' THEN 0 ELSE 1 END  /* mandatory wins */
) as ce
OUTER APPLY
(
SELECT TOP 1 cd.StatusDescriptionENG, cd.StatusDescriptionHEB
FROM CarDownTime as cd
WHERE dr.ID = cd.[CarId] AND dr.DayDate BETWEEN cd.[TreatmentStartDate] AND cd.[TreatmentEndDate]
) as cdnt 
--WHERE s.StatusDescriptionENG = 'Available'
ORDER BY dr.ID ,dr.DayDate

END
--WHERE s.StatusDescriptionENG = 'CompanyEventMandatory'
GO
