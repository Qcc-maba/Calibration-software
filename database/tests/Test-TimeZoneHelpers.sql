/*
    MBA-1020: the time zone helpers.                                              Reads only, writes nothing.

    dbo.fnIsraelNow, dbo.fnIsraelToday, dbo.fnIsraelToUtc, dbo.fnUtcToIsrael, dbo.fnIsraelDayUtc,
    dbo.fnPriorityMinutesToUtc, dbo.fnPriorityMinutesToDate, dbo.fnUtcToPriorityMinutes,
    dbo.fnDateToPriorityMinutes.

    - Winter is +02:00, summer +03:00, whatever zone the server runs in.
    - The hour that repeats when the clocks go back (2026-10-25 01:00-02:00) is read as its first pass;
      a time in the hour skipped when they go forward (2027-03-26 02:00-03:00) is moved forward an hour.
    - Israel days are 24 hours, 25 on the day the clocks go back and 23 on the day they go forward.
    - Priority: 0 and NULL are "none", 3000-12-31 is "never" and is not shifted, a date-only value is
      never shifted, and seconds are truncated on the way out. 20509062 minutes = 2026-12-29 09:42 local,
      as Priority computed it on 2026-12-29.

    Run on the local test copy (or STAGE):
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-TimeZoneHelpers.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(100), Actual NVARCHAR(100));
DECLARE @Never INT = DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)), CAST('30001231' AS DATETIME2(0)));
DECLARE @T NVARCHAR(30) = N'yyyy-MM-dd HH:mm:ss';   /* FORMAT pattern for the comparisons */

/* 1. Israel local -> UTC */
INSERT @Out (Test, Expected, Actual)
VALUES (N'1a winter local to UTC',                N'2026-12-29 07:00:00', FORMAT(dbo.fnIsraelToUtc('2026-12-29T09:00:00'), @T)),
       (N'1b summer local to UTC',                N'2026-07-01 09:00:00', FORMAT(dbo.fnIsraelToUtc('2026-07-01T12:00:00'), @T)),
       (N'1c repeated autumn hour = first pass',  N'2026-10-24 22:30:00', FORMAT(dbo.fnIsraelToUtc('2026-10-25T01:30:00'), @T)),
       (N'1d hour after the change is winter',    N'2026-10-25 00:30:00', FORMAT(dbo.fnIsraelToUtc('2026-10-25T02:30:00'), @T)),
       (N'1e skipped spring hour moves forward',  N'2027-03-26 00:30:00', FORMAT(dbo.fnIsraelToUtc('2027-03-26T02:30:00'), @T)),
       (N'1f local midnight in winter',           N'2026-12-28 22:00:00', FORMAT(dbo.fnIsraelToUtc('2026-12-29T00:00:00'), @T)),
       (N'1g NULL stays NULL',                    N'NULL',                ISNULL(FORMAT(dbo.fnIsraelToUtc(NULL), @T), N'NULL'));

/* 2. UTC -> Israel local */
INSERT @Out (Test, Expected, Actual)
VALUES (N'2a winter UTC to local',                N'2026-12-29 09:00:00', FORMAT(dbo.fnUtcToIsrael('2026-12-29T07:00:00'), @T)),
       (N'2b summer UTC to local',                N'2026-07-01 12:00:00', FORMAT(dbo.fnUtcToIsrael('2026-07-01T09:00:00'), @T)),
       (N'2c first pass of the repeated hour',    N'2026-10-25 01:30:00', FORMAT(dbo.fnUtcToIsrael('2026-10-24T22:30:00'), @T)),
       (N'2d second pass of the repeated hour',   N'2026-10-25 01:30:00', FORMAT(dbo.fnUtcToIsrael('2026-10-24T23:30:00'), @T)),
       (N'2e 22:30 UTC in winter is tomorrow',    N'2026-12-30 00:30:00', FORMAT(dbo.fnUtcToIsrael('2026-12-29T22:30:00'), @T)),
       (N'2f NULL stays NULL',                    N'NULL',                ISNULL(FORMAT(dbo.fnUtcToIsrael(NULL), @T), N'NULL'));

/* 3. now and today: +2 or +3 hours from UTC, and today is the date of now */
DECLARE @Utc DATETIME2(3) = SYSUTCDATETIME(), @Now DATETIME2(3) = dbo.fnIsraelNow(), @Today DATE = dbo.fnIsraelToday();
INSERT @Out (Test, Expected, Actual)
VALUES (N'3a now is UTC +120 or +180 minutes',    N'yes', CASE WHEN DATEDIFF(SECOND, @Utc, @Now) BETWEEN 7199 AND 7201
                                                                 OR DATEDIFF(SECOND, @Utc, @Now) BETWEEN 10799 AND 10801 THEN N'yes'
                                                               ELSE CONCAT(N'no: ', DATEDIFF(SECOND, @Utc, @Now), N' s') END),
       (N'3b now agrees with fnUtcToIsrael',      N'yes', CASE WHEN ABS(DATEDIFF(MILLISECOND, dbo.fnUtcToIsrael(@Utc), @Now)) < 2000 THEN N'yes' ELSE N'no' END),
       (N'3c today is the date of now',           N'yes', CASE WHEN @Today = CAST(@Now AS DATE)
                                                                 OR (CAST(@Now AS TIME) < '00:00:02' AND @Today = DATEADD(DAY, 1, CAST(@Now AS DATE)))
                                                               THEN N'yes' ELSE CONCAT(N'no: ', @Today, N' vs ', @Now) END);

/* 4. the UTC bounds of an Israel day */
INSERT @Out (Test, Expected, Actual)
SELECT N'4a winter day bounds',              N'2026-12-28 22:00:00 | 2026-12-29 22:00:00 | 24h', CONCAT(FORMAT(FromUtc, @T), N' | ', FORMAT(ToUtc, @T), N' | ', DATEDIFF(HOUR, FromUtc, ToUtc), N'h') FROM dbo.fnIsraelDayUtc('2026-12-29')
UNION ALL
SELECT N'4b summer day bounds',              N'2026-06-30 21:00:00 | 2026-07-01 21:00:00 | 24h', CONCAT(FORMAT(FromUtc, @T), N' | ', FORMAT(ToUtc, @T), N' | ', DATEDIFF(HOUR, FromUtc, ToUtc), N'h') FROM dbo.fnIsraelDayUtc('2026-07-01')
UNION ALL
SELECT N'4c day the clocks go back is 25h',  N'2026-10-24 21:00:00 | 2026-10-25 22:00:00 | 25h', CONCAT(FORMAT(FromUtc, @T), N' | ', FORMAT(ToUtc, @T), N' | ', DATEDIFF(HOUR, FromUtc, ToUtc), N'h') FROM dbo.fnIsraelDayUtc('2026-10-25')
UNION ALL
SELECT N'4d day the clocks go forward is 23h', N'2027-03-25 22:00:00 | 2027-03-26 21:00:00 | 23h', CONCAT(FORMAT(FromUtc, @T), N' | ', FORMAT(ToUtc, @T), N' | ', DATEDIFF(HOUR, FromUtc, ToUtc), N'h') FROM dbo.fnIsraelDayUtc('2027-03-26');

/* 5. Priority minutes -> UTC moment */
INSERT @Out (Test, Expected, Actual)
VALUES (N'5a Priority winter minute to UTC',      N'2026-12-29 07:42:00', FORMAT(dbo.fnPriorityMinutesToUtc(20509062), @T)),
       (N'5b Priority summer minute to UTC',      N'2026-07-01 09:00:00', FORMAT(dbo.fnPriorityMinutesToUtc(DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)), CAST('2026-07-01T12:00:00' AS DATETIME2(0)))), @T)),
       (N'5c Priority 0 is none',                 N'NULL',                ISNULL(FORMAT(dbo.fnPriorityMinutesToUtc(0), @T), N'NULL')),
       (N'5d Priority NULL is none',              N'NULL',                ISNULL(FORMAT(dbo.fnPriorityMinutesToUtc(NULL), @T), N'NULL')),
       (N'5e Priority never sentinel not shifted', N'3000-12-31 00:00:00', FORMAT(dbo.fnPriorityMinutesToUtc(@Never), @T));

/* 6. Priority minutes -> calendar date, never shifted */
INSERT @Out (Test, Expected, Actual)
VALUES (N'6a Priority date',                      N'2026-12-29', CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(20509062), 23)),
       (N'6b late evening stays the same day',    N'2026-12-29', CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)), CAST('2026-12-29T23:30:00' AS DATETIME2(0)))), 23)),
       (N'6c just after midnight stays that day', N'2026-12-30', CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(DATEDIFF(MINUTE, CAST('19880101' AS DATETIME2(0)), CAST('2026-12-30T00:30:00' AS DATETIME2(0)))), 23)),
       (N'6d Priority 0 is none',                 N'NULL',       ISNULL(CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(0), 23), N'NULL')),
       (N'6e never sentinel',                     N'3000-12-31', CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(@Never), 23));

/* 7. UTC moment -> Priority minutes, and the round trip */
INSERT @Out (Test, Expected, Actual)
VALUES (N'7a UTC to Priority minutes',            N'20509062', CONVERT(NVARCHAR(20), dbo.fnUtcToPriorityMinutes('2026-12-29T07:42:00'))),
       (N'7b seconds truncated, not rounded',     N'20509062', CONVERT(NVARCHAR(20), dbo.fnUtcToPriorityMinutes('2026-12-29T07:42:59.900'))),
       (N'7c NULL stays NULL',                    N'NULL',     ISNULL(CONVERT(NVARCHAR(20), dbo.fnUtcToPriorityMinutes(NULL)), N'NULL')),
       (N'7d round trip in summer',               N'2026-07-01 09:00:00', FORMAT(dbo.fnPriorityMinutesToUtc(dbo.fnUtcToPriorityMinutes('2026-07-01T09:00:00')), @T)),
       (N'7e round trip in winter',               N'2026-12-29 07:42:00', FORMAT(dbo.fnPriorityMinutesToUtc(dbo.fnUtcToPriorityMinutes('2026-12-29T07:42:00')), @T)),
       (N'7f second pass of repeated hour -> first', N'2026-10-24 22:30:00', FORMAT(dbo.fnPriorityMinutesToUtc(dbo.fnUtcToPriorityMinutes('2026-10-24T23:30:00')), @T));

/* 8. a calendar date -> Priority minutes at that day's midnight, never shifted */
INSERT @Out (Test, Expected, Actual)
VALUES (N'8a date to Priority minutes',            N'20508480', CONVERT(NVARCHAR(20), dbo.fnDateToPriorityMinutes('2026-12-29'))),
       (N'8b summer date not shifted',            N'2026-07-01', CONVERT(NVARCHAR(10), dbo.fnPriorityMinutesToDate(dbo.fnDateToPriorityMinutes('2026-07-01')), 23)),
       (N'8c NULL stays NULL',                    N'NULL',     ISNULL(CONVERT(NVARCHAR(20), dbo.fnDateToPriorityMinutes(NULL)), N'NULL'));

SELECT Test, Expected, Actual, Result = CASE WHEN Actual = Expected THEN N'PASS' ELSE N'FAIL' END
FROM @Out ORDER BY Seq;
