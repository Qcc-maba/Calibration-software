/*
    Tests: dbo.GetAllCars marks company events on their Israel days                     MBA-1020
    ---------------------------------------------------------------------------------------------
    CalendarEvents.StartDate/EndDate are UTC moments since MBA-1020; the car dialog's week and days
    are Israel days. The browser test found a 01:00 event marking the previous day too; the PR #177
    review added the end-exclusive, mandatory-first and overlapping-week rules.

        1  winter: an event 01:00-02:00 Israel time marks its own day only (not the UTC day before)
        2  an event ending at 00:00 does not mark the next day
        3  ...also when it ends at midnight after the last day of the week (the day is still marked)
        4  a mandatory event wins over an optional and a personal event on the same day
        5  a personal event does not hide a company event on the same day
        6  an event crossing the start of the week marks its days inside the week
        7  ...and the days inside the previous week
        8  summer (+03): an event 01:00-02:00 marks its own day only

    Events on 2030 dates, inside a transaction that is rolled back. Needs one Available car (the
    procedure returns a row per car and day). Not for PROD.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

IF DB_NAME() = N'CalibratorProd'
    THROW 51000, 'Test-GetAllCarsEventDays writes inside a transaction: not on PROD.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(120), Expected NVARCHAR(40), Actual NVARCHAR(200), Result NVARCHAR(40));

DECLARE @Mandatory INT = (SELECT TOP 1 StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = N'CompanyEventMandatory'),
        @Optional  INT = (SELECT TOP 1 StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = N'CompanyEventOptional');
DECLARE @Personal  INT = (SELECT TOP 1 s.StatusId FROM dbo.Statuses AS s
                          WHERE s.StatusCategoryId = (SELECT StatusCategoryId FROM dbo.Statuses WHERE StatusId = @Optional)
                            AND s.StatusDescriptionENG NOT LIKE N'CompanyEvent%' ORDER BY s.StatusId);
DECLARE @HasCar BIT = IIF(EXISTS (
    SELECT 1 FROM dbo.Cars AS c JOIN dbo.Statuses AS s ON s.StatusId = c.CarStatusId
    WHERE s.StatusDescriptionENG = N'Available'), 1, 0);

IF @Mandatory IS NULL OR @Optional IS NULL OR @Personal IS NULL OR @HasCar = 0
BEGIN
    SELECT Seq = 0, Test = N'setup: company and personal event types, one Available car', Expected = N'found',
           Actual = CONCAT(N'mandatory ', @Mandatory, N', optional ', @Optional, N', personal ', @Personal, N', car ', @HasCar),
           Result = N'FAIL - nothing below can run';
    RETURN;
END;

CREATE TABLE #R (CarId INT, MabaNumber NVARCHAR(400), Model NVARCHAR(400), LicenseNumber NVARCHAR(400), Seats NVARCHAR(50),
                 DayDate DATE, OrderNumber NVARCHAR(50), AssignDate NVARCHAR(50), AssignQuater0 NVARCHAR(10),
                 AssignQuater1 NVARCHAR(10), AssignQuater2 NVARCHAR(10), AssignQuater3 NVARCHAR(10),
                 CarStatusENG NVARCHAR(400), CarStatusHEB NVARCHAR(400), IsCompanyEventMandatory INT);
DECLARE @Flags TABLE (WeekStart DATE, DayDate DATE, Flag INT);  /* a table variable survives the ROLLBACK below */

BEGIN TRANSACTION;

/* Israel wall-clock times, stored as UTC like the app stores them */
INSERT dbo.CalendarEvents (StartDate, EndDate, EventTypeId, Comments)
VALUES
 /* 1 */ (dbo.fnIsraelToUtc('2030-01-08T01:00:00'), dbo.fnIsraelToUtc('2030-01-08T02:00:00'), @Optional,  N'MBA-1020 test 1'),
 /* 2 */ (dbo.fnIsraelToUtc('2030-01-14T09:00:00'), dbo.fnIsraelToUtc('2030-01-15T00:00:00'), @Optional,  N'MBA-1020 test 2'),
 /* 3 */ (dbo.fnIsraelToUtc('2030-01-17T09:00:00'), dbo.fnIsraelToUtc('2030-01-18T00:00:00'), @Optional,  N'MBA-1020 test 3'),
 /* 4 */ (dbo.fnIsraelToUtc('2030-01-22T10:00:00'), dbo.fnIsraelToUtc('2030-01-22T11:00:00'), @Personal,  N'MBA-1020 test 4'),
         (dbo.fnIsraelToUtc('2030-01-22T10:00:00'), dbo.fnIsraelToUtc('2030-01-22T11:00:00'), @Optional,  N'MBA-1020 test 4'),
         (dbo.fnIsraelToUtc('2030-01-22T10:00:00'), dbo.fnIsraelToUtc('2030-01-22T11:00:00'), @Mandatory, N'MBA-1020 test 4'),
 /* 5 */ (dbo.fnIsraelToUtc('2030-01-23T10:00:00'), dbo.fnIsraelToUtc('2030-01-23T11:00:00'), @Personal,  N'MBA-1020 test 5'),
         (dbo.fnIsraelToUtc('2030-01-23T12:00:00'), dbo.fnIsraelToUtc('2030-01-23T13:00:00'), @Optional,  N'MBA-1020 test 5'),
 /* 6/7 */ (dbo.fnIsraelToUtc('2030-01-24T10:00:00'), dbo.fnIsraelToUtc('2030-01-28T10:00:00'), @Optional, N'MBA-1020 test 6'),
 /* 8 */ (dbo.fnIsraelToUtc('2030-08-06T01:00:00'), dbo.fnIsraelToUtc('2030-08-06T02:00:00'), @Optional,  N'MBA-1020 test 8');

DECLARE @Weeks TABLE (WeekStart DATE PRIMARY KEY);
INSERT @Weeks VALUES ('2030-01-06'), ('2030-01-13'), ('2030-01-20'), ('2030-01-27'), ('2030-08-04');
DECLARE @W DATE, @E DATE;
DECLARE wk CURSOR LOCAL FAST_FORWARD FOR SELECT WeekStart FROM @Weeks;
OPEN wk; FETCH NEXT FROM wk INTO @W;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @E = DATEADD(DAY, 4, @W);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.GetAllCars @StartWeekDate = @W, @EndWeekDate = @E;
    INSERT @Flags (WeekStart, DayDate, Flag) SELECT @W, DayDate, MAX(IsCompanyEventMandatory) FROM #R GROUP BY DayDate;
    FETCH NEXT FROM wk INTO @W;
END;
CLOSE wk; DEALLOCATE wk;

ROLLBACK TRANSACTION;

DECLARE @Expect TABLE (Seq INT, Test NVARCHAR(120), DayDate DATE, Flag INT);
INSERT @Expect VALUES
 (1, N'1 winter 01:00-02:00 on 08.01: the UTC day before (07.01) is not marked', '2030-01-07', 0),
 (2, N'1 winter 01:00-02:00 on 08.01: its own day is marked (optional = 2)',     '2030-01-08', 2),
 (3, N'2 event 09:00 14.01 to 00:00 15.01: 14.01 is marked',                     '2030-01-14', 2),
 (4, N'2 ...and 15.01 (the midnight end) is not',                                '2030-01-15', 0),
 (5, N'3 ending at midnight after the week''s last day: 17.01 is still marked',   '2030-01-17', 2),
 (6, N'4 mandatory + optional + personal on 22.01: mandatory (1) wins',           '2030-01-22', 1),
 (7, N'5 personal + optional on 23.01: the company event shows (2)',             '2030-01-23', 2),
 (8, N'6 event 24.01-28.01 crossing the week start: 27.01 is marked',            '2030-01-27', 2),
 (9, N'6 ...28.01 (ends 10:00) is marked',                                       '2030-01-28', 2),
 (10, N'6 ...29.01 is not',                                                      '2030-01-29', 0),
 (11, N'7 ...and in the previous week 24.01 is marked',                          '2030-01-24', 2),
 (12, N'8 summer 01:00-02:00 on 06.08: the UTC day before (05.08) is not marked', '2030-08-05', 0),
 (13, N'8 summer 01:00-02:00 on 06.08: its own day is marked',                   '2030-08-06', 2);

INSERT @Out (Test, Expected, Actual, Result)
SELECT x.Test, CAST(x.Flag AS NVARCHAR(10)), ISNULL(CAST(f.Flag AS NVARCHAR(10)), N'no row'),
       CASE WHEN f.Flag = x.Flag THEN N'PASS' ELSE N'FAIL' END
FROM @Expect AS x
OUTER APPLY (SELECT TOP 1 Flag FROM @Flags WHERE DayDate = x.DayDate) AS f
ORDER BY x.Seq;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
SELECT Passed = SUM(IIF(Result = N'PASS', 1, 0)), Total = COUNT(*), Leftover = (SELECT COUNT(*) FROM dbo.CalendarEvents WHERE Comments LIKE N'MBA-1020 test %') FROM @Out;
