/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index on dbo.CalibrationCycleSpecialCalculations needs them, and so
   does every procedure that writes the table, which keeps the settings it was created with. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationCycleSpecialCalculations                                            MBA-502
    ---------------------------------------------------------------------------------------------
    Saves the Special Calculations of one chamber cycle (F0, humidity distribution), so they are kept
    with the calibration (Nofar, Jira 39422: option 1) and can be read back by
    dbo.GetCalibrationCycleSpecialCalculations after a reload. See
    dbo.CalibrationCycleSpecialCalculations for what is stored and why.

    Each type sent replaces the saved calculation of that type on the cycle; a type NOT sent is kept.
    The app holds only the calculations run in the current session, so replacing the whole set would
    erase, say, a humidity distribution saved yesterday when only F0 is recalculated today. [] changes
    nothing.

    @OrderDetailsItemId + @CalibrationCycleStartDate  the cycle (the key of dbo.CalibrationCycles;
            the same value the app sends to dbo.SaveCalibrationCycleMarkers). It must exist and be live.

    @Calculations  JSON array, at most one object per type:
        {"Type": "F0",
         "RangeStart": "2026-12-28T07:00:00.000Z", "RangeEnd": "2026-12-28T07:30:00.000Z",
         "ReferenceTemperature": 121.1, "ZValue": 10,
         "Channels": [{"Channel": 1, "F0Minutes": 12.34},
                      {"Channel": 2, "NotCalculated": "GapTooLong", "GapSeconds": 95},
                      {"Channel": 3, "NotCalculated": "TooFewReadings"}]}
        {"Type": "HumidityDistribution",
         "RangeStart": "...Z", "RangeEnd": "...Z",
         "ReferenceTemperatureChannel": 3, "ReferenceHumidityChannel": 4,
         "Channels": [{"Channel": 1, "Average": 45.1, "Min": 44.0, "Max": 46.3}]}
        RangeStart/End  the marker range, in UTC with a Z (MBA-1020), start before end.
        Channel         the logger channel number (the n of Ch_n), once per calculation.
        F0 channel      F0Minutes (>= 0), or NotCalculated (Nofar, 39496): GapTooLong with
                        GapSeconds (> 0), or TooFewReadings with no GapSeconds.
        Humidity channel  Average, Min and Max, Min <= Max.
        Every calculation has at least one channel. Key names are checked exactly, so a misspelled
        key is refused rather than read as absent, and a key of the other type is refused too.

    Refused with THROW 51000 and a message: an unknown user, a cycle that does not exist or is
    deleted, malformed JSON, an unknown key, an unknown or repeated Type, a time that does not
    convert, a value that is not a number (blank text included), a number too large for its column
    ("out of range", said apart from "not a number"), and every rule above. A refusal refuses the
    whole call, so the app shows it and nothing of that save is kept.

    @Apply  0 (default) writes nothing and returns what would be saved; 1 saves.
    A type sent exactly as saved writes nothing (Outcome NoChange).

    One result set: one row per type sent - Outcome (WouldSave | Saved | NoChange), CalculationType.
    [] returns no rows.

    MBA-1030: refuses (55001, dbo.ThrowIfReportResultsLocked) a change while the report is being
    updated (an Open dbo.CalibrationReportRevision); an unchanged re-save passes.
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationCycleSpecialCalculations
    @LoggedInUserEmail         NVARCHAR(255),
    @OrderDetailsItemId        INT,
    @CalibrationCycleStartDate DATETIME2(0),
    @Calculations              NVARCHAR(MAX),
    @Apply                     BIT = 0
/*
EXEC dbo.SaveCalibrationCycleSpecialCalculations
    @LoggedInUserEmail = N'ezequiel_lo@mba.co.il', @OrderDetailsItemId = 3077,
    @CalibrationCycleStartDate = '2026-10-20 06:00:00',
    @Calculations = N'[{"Type":"F0","RangeStart":"2026-10-20T07:00:00Z","RangeEnd":"2026-10-20T07:30:00Z",
                        "ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":12.34}]}]',
    @Apply = 0
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);

    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @CalibrationCycleStartDate IS NULL
        THROW 51000, 'CalibrationCycleStartDate is needed.', 1;
    IF @Calculations IS NULL OR ISJSON(@Calculations) = 0
       OR LEFT(LTRIM(REPLACE(REPLACE(REPLACE(@Calculations, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')), 1) <> N'['
        THROW 51000, 'Calculations must be a JSON array.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Calculations) AS e WHERE e.[type] <> 5)
        THROW 51000, 'Every calculation must be a JSON object.', 1;
    /* JSON paths are case-sensitive: a misspelled key would silently read as absent */
    IF EXISTS (SELECT 1 FROM OPENJSON(@Calculations) AS e
               CROSS APPLY OPENJSON(e.[value]) AS k
               WHERE k.[key] COLLATE Latin1_General_100_BIN2
                     NOT IN (N'Type', N'RangeStart', N'RangeEnd', N'ReferenceTemperature', N'ZValue',
                             N'ReferenceTemperatureChannel', N'ReferenceHumidityChannel', N'Channels'))
        THROW 51000, 'Unknown key in a calculation: only Type, RangeStart, RangeEnd, ReferenceTemperature, ZValue, ReferenceTemperatureChannel, ReferenceHumidityChannel and Channels are read.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Calculations) AS e
               WHERE NOT EXISTS (SELECT 1 FROM OPENJSON(e.[value]) AS k
                                 WHERE k.[key] COLLATE Latin1_General_100_BIN2 = N'Channels' AND k.[type] = 4))
        THROW 51000, 'Every calculation needs Channels, a JSON array.', 1;

    /* ---- the calculations as sent ---------------------------------------------------------- */
    /* Read as text, then converted here: a value that does not convert gets a refusal of its own
       instead of a raw conversion error, and a time zone is refused instead of dropped. */
    DROP TABLE IF EXISTS #SentCalc;
    SELECT Ord = CONVERT(INT, e.[key]), j.*
    INTO #SentCalc
    FROM OPENJSON(@Calculations) AS e
    CROSS APPLY OPENJSON(e.[value])
         WITH (CalculationType             NVARCHAR(100) N'$.Type',
               RangeStart                  NVARCHAR(100) N'$.RangeStart',
               RangeEnd                    NVARCHAR(100) N'$.RangeEnd',
               ReferenceTemperature        NVARCHAR(100) N'$.ReferenceTemperature',
               ZValue                      NVARCHAR(100) N'$.ZValue',
               ReferenceTemperatureChannel NVARCHAR(100) N'$.ReferenceTemperatureChannel',
               ReferenceHumidityChannel    NVARCHAR(100) N'$.ReferenceHumidityChannel',
               Channels                    NVARCHAR(MAX) N'$.Channels' AS JSON) AS j;

    IF EXISTS (SELECT 1 FROM #SentCalc AS c CROSS APPLY OPENJSON(c.Channels) AS ch WHERE ch.[type] <> 5)
        THROW 51000, 'Every channel must be a JSON object.', 1;
    IF EXISTS (SELECT 1 FROM #SentCalc AS c
               CROSS APPLY OPENJSON(c.Channels) AS ch
               CROSS APPLY OPENJSON(ch.[value]) AS k
               WHERE k.[key] COLLATE Latin1_General_100_BIN2
                     NOT IN (N'Channel', N'F0Minutes', N'NotCalculated', N'GapSeconds', N'Average', N'Min', N'Max'))
        THROW 51000, 'Unknown key in a channel: only Channel, F0Minutes, NotCalculated, GapSeconds, Average, Min and Max are read.', 1;

    DROP TABLE IF EXISTS #SentCh;
    SELECT c.Ord, j.*
    INTO #SentCh
    FROM #SentCalc AS c
    CROSS APPLY OPENJSON(c.Channels) AS ch
    CROSS APPLY OPENJSON(ch.[value])
         WITH (ChannelNumber   NVARCHAR(100) N'$.Channel',
               F0Minutes       NVARCHAR(100) N'$.F0Minutes',
               NotCalculated   NVARCHAR(100) N'$.NotCalculated',
               GapSeconds      NVARCHAR(100) N'$.GapSeconds',
               HumidityAverage NVARCHAR(100) N'$.Average',
               HumidityMin     NVARCHAR(100) N'$.Min',
               HumidityMax     NVARCHAR(100) N'$.Max') AS j;

    /* MBA-1020: times are UTC and must say so with a Z; the Z is dropped before the conversion */
    IF EXISTS (SELECT 1 FROM #SentCalc AS s
               CROSS APPLY (VALUES (RTRIM(s.RangeStart)), (RTRIM(s.RangeEnd))) AS t(v)
               WHERE t.v IS NULL OR t.v NOT LIKE N'%[Zz]')
        THROW 51000, 'RangeStart and RangeEnd are needed, in UTC: send them as yyyy-mm-ddThh:mi:ss.mmmZ (with the Z, no +hh:mm).', 1;
    UPDATE #SentCalc
    SET RangeStart = LEFT(RTRIM(RangeStart), LEN(RTRIM(RangeStart)) - 1),
        RangeEnd   = LEFT(RTRIM(RangeEnd), LEN(RTRIM(RangeEnd)) - 1);
    IF EXISTS (SELECT 1 FROM #SentCalc AS s
               CROSS APPLY (VALUES (s.RangeStart), (s.RangeEnd)) AS t(v)
               WHERE t.v NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                  /* a time alone ("10:00") would convert to 1900-01-01 */
                  OR TRY_CONVERT(DATETIME2(3), t.v, 126) IS NULL)
        THROW 51000, 'RangeStart or RangeEnd is not a valid date and time: send yyyy-mm-ddThh:mi:ss.mmmZ.', 1;

    /* Numbers, in two steps so each refusal says what is wrong (review of #188):
       1. a number at all - FLOAT reads both "12.5" and "1.2e-5". Blank text is refused here: FLOAT
          reads '' as 0, which would store a calculated F0 of 0 minutes or a Tref of 0 C;
       2. it fits its own column - a decimal text converts directly, an exponent through FLOAT. */
    IF EXISTS (SELECT 1 FROM #SentCalc AS s
               CROSS APPLY (VALUES (s.ReferenceTemperature), (s.ZValue)) AS n(v)
               WHERE n.v IS NOT NULL AND (LTRIM(RTRIM(n.v)) = N'' OR TRY_CONVERT(FLOAT, n.v) IS NULL))
        THROW 51000, 'ReferenceTemperature and ZValue must be numbers.', 1;
    IF EXISTS (SELECT 1 FROM #SentCh AS s
               CROSS APPLY (VALUES (s.F0Minutes), (s.GapSeconds), (s.HumidityAverage), (s.HumidityMin), (s.HumidityMax)) AS n(v)
               WHERE n.v IS NOT NULL AND (LTRIM(RTRIM(n.v)) = N'' OR TRY_CONVERT(FLOAT, n.v) IS NULL))
        THROW 51000, 'F0Minutes, GapSeconds, Average, Min and Max must be numbers.', 1;
    IF EXISTS (SELECT 1 FROM #SentCalc AS s
               CROSS APPLY (VALUES (s.ReferenceTemperature), (s.ZValue)) AS n(v)
               WHERE n.v IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(18,6), n.v), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, n.v))) IS NULL)
        THROW 51000, 'ReferenceTemperature or ZValue is out of range (at most 12 digits before the point).', 1;
    IF EXISTS (SELECT 1 FROM #SentCh AS s
               WHERE s.F0Minutes IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(38,6), s.F0Minutes), TRY_CONVERT(DECIMAL(38,6), TRY_CONVERT(FLOAT, s.F0Minutes))) IS NULL)
        THROW 51000, 'F0Minutes is out of range (at most 32 digits before the point).', 1;
    IF EXISTS (SELECT 1 FROM #SentCh AS s
               WHERE s.GapSeconds IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(18,3), s.GapSeconds), TRY_CONVERT(DECIMAL(18,3), TRY_CONVERT(FLOAT, s.GapSeconds))) IS NULL)
        THROW 51000, 'GapSeconds is out of range (at most 15 digits before the point).', 1;
    IF EXISTS (SELECT 1 FROM #SentCh AS s
               CROSS APPLY (VALUES (s.HumidityAverage), (s.HumidityMin), (s.HumidityMax)) AS n(v)
               WHERE n.v IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(18,6), n.v), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, n.v))) IS NULL)
        THROW 51000, 'Average, Min or Max is out of range (at most 12 digits before the point).', 1;
    /* channel numbers are whole: "1.5" or "1.0" is refused, not rounded onto another channel */
    IF EXISTS (SELECT 1 FROM #SentCalc AS s
               CROSS APPLY (VALUES (s.ReferenceTemperatureChannel), (s.ReferenceHumidityChannel)) AS n(v)
               WHERE n.v IS NOT NULL AND (TRY_CONVERT(INT, n.v) IS NULL OR TRY_CONVERT(INT, n.v) <= 0))
       OR EXISTS (SELECT 1 FROM #SentCh AS s
                  WHERE s.ChannelNumber IS NULL OR TRY_CONVERT(INT, s.ChannelNumber) IS NULL OR TRY_CONVERT(INT, s.ChannelNumber) <= 0)
        THROW 51000, 'Channel, ReferenceTemperatureChannel and ReferenceHumidityChannel must be whole numbers above 0.', 1;

    DROP TABLE IF EXISTS #New;
    SELECT s.Ord,
           CalculationType             = NULLIF(LTRIM(RTRIM(s.CalculationType)), N'') COLLATE DATABASE_DEFAULT,
           RangeStart                  = CONVERT(DATETIME2(3), s.RangeStart, 126),
           RangeEnd                    = CONVERT(DATETIME2(3), s.RangeEnd, 126),
           ReferenceTemperature        = CONVERT(DECIMAL(18,6), COALESCE(TRY_CONVERT(DECIMAL(18,6), s.ReferenceTemperature), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.ReferenceTemperature)))),
           ZValue                      = CONVERT(DECIMAL(18,6), COALESCE(TRY_CONVERT(DECIMAL(18,6), s.ZValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.ZValue)))),
           ReferenceTemperatureChannel = TRY_CONVERT(INT, s.ReferenceTemperatureChannel),
           ReferenceHumidityChannel    = TRY_CONVERT(INT, s.ReferenceHumidityChannel)
    INTO #New
    FROM #SentCalc AS s;

    DROP TABLE IF EXISTS #NewCh;
    SELECT s.Ord,
           ChannelNumber   = CONVERT(INT, s.ChannelNumber),
           F0Minutes       = CONVERT(DECIMAL(38,6), COALESCE(TRY_CONVERT(DECIMAL(38,6), s.F0Minutes), TRY_CONVERT(DECIMAL(38,6), TRY_CONVERT(FLOAT, s.F0Minutes)))),
           NotCalculated   = CONVERT(NVARCHAR(20), NULLIF(LTRIM(RTRIM(s.NotCalculated)), N'')) COLLATE DATABASE_DEFAULT,
           GapSeconds      = CONVERT(DECIMAL(18,3), COALESCE(TRY_CONVERT(DECIMAL(18,3), s.GapSeconds), TRY_CONVERT(DECIMAL(18,3), TRY_CONVERT(FLOAT, s.GapSeconds)))),
           HumidityAverage = CONVERT(DECIMAL(18,6), COALESCE(TRY_CONVERT(DECIMAL(18,6), s.HumidityAverage), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.HumidityAverage)))),
           HumidityMin     = CONVERT(DECIMAL(18,6), COALESCE(TRY_CONVERT(DECIMAL(18,6), s.HumidityMin), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.HumidityMin)))),
           HumidityMax     = CONVERT(DECIMAL(18,6), COALESCE(TRY_CONVERT(DECIMAL(18,6), s.HumidityMax), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.HumidityMax))))
    INTO #NewCh
    FROM #SentCh AS s;

    /* ---- the rules ------------------------------------------------------------------------- */
    /* compared in binary so that "f0" is refused, not stored in another spelling */
    IF EXISTS (SELECT 1 FROM #New
               WHERE CalculationType IS NULL
                  OR CalculationType COLLATE Latin1_General_100_BIN2 NOT IN (N'F0', N'HumidityDistribution'))
        THROW 51000, 'Type must be F0 or HumidityDistribution.', 1;
    IF EXISTS (SELECT 1 FROM #New GROUP BY CalculationType HAVING COUNT(*) > 1)
        THROW 51000, 'One calculation of each type per save.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE RangeStart >= RangeEnd)
        THROW 51000, 'RangeStart must be before RangeEnd.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE CalculationType = N'F0'
                 AND (ReferenceTemperature IS NULL OR ZValue IS NULL
                      OR ReferenceTemperatureChannel IS NOT NULL OR ReferenceHumidityChannel IS NOT NULL))
        THROW 51000, 'F0 needs ReferenceTemperature and ZValue, and takes no reference channels.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE CalculationType = N'F0' AND ZValue <= 0)
        THROW 51000, 'ZValue must be above 0.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE CalculationType = N'HumidityDistribution'
                 AND (ReferenceTemperatureChannel IS NULL OR ReferenceHumidityChannel IS NULL
                      OR ReferenceTemperature IS NOT NULL OR ZValue IS NOT NULL))
        THROW 51000, 'HumidityDistribution needs ReferenceTemperatureChannel and ReferenceHumidityChannel, and takes no ReferenceTemperature or ZValue.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE CalculationType = N'HumidityDistribution' AND ReferenceTemperatureChannel = ReferenceHumidityChannel)
        THROW 51000, 'The reference temperature and humidity channels must differ.', 1;
    IF EXISTS (SELECT 1 FROM #New AS n WHERE NOT EXISTS (SELECT 1 FROM #NewCh AS c WHERE c.Ord = n.Ord))
        THROW 51000, 'Every calculation needs at least one channel.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh GROUP BY Ord, ChannelNumber HAVING COUNT(*) > 1)
        THROW 51000, 'A channel appears twice in one calculation.', 1;

    /* F0 channels: a value, or why there is none (39496) */
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'F0'
                 AND COALESCE(c.HumidityAverage, c.HumidityMin, c.HumidityMax) IS NOT NULL)
        THROW 51000, 'An F0 channel takes no Average, Min or Max.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'F0'
                 AND (c.F0Minutes IS NULL AND c.NotCalculated IS NULL
                      OR c.F0Minutes IS NOT NULL AND c.NotCalculated IS NOT NULL))
        THROW 51000, 'An F0 channel has either F0Minutes or NotCalculated.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'F0' AND c.F0Minutes < 0)
        THROW 51000, 'F0Minutes must not be negative.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'F0' AND c.NotCalculated IS NOT NULL
                 AND c.NotCalculated COLLATE Latin1_General_100_BIN2 NOT IN (N'GapTooLong', N'TooFewReadings'))
        THROW 51000, 'NotCalculated must be GapTooLong or TooFewReadings.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'F0'
                 AND (   (c.NotCalculated = N'GapTooLong' AND (c.GapSeconds IS NULL OR c.GapSeconds <= 0))
                      OR (ISNULL(c.NotCalculated, N'') <> N'GapTooLong' AND c.GapSeconds IS NOT NULL)))
        THROW 51000, 'GapSeconds (above 0) goes with NotCalculated = GapTooLong, and only with it.', 1;

    /* humidity channels */
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'HumidityDistribution'
                 AND (c.F0Minutes IS NOT NULL OR c.NotCalculated IS NOT NULL OR c.GapSeconds IS NOT NULL))
        THROW 51000, 'A HumidityDistribution channel takes no F0Minutes, NotCalculated or GapSeconds.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh AS c JOIN #New AS n ON n.Ord = c.Ord
               WHERE n.CalculationType = N'HumidityDistribution'
                 AND (c.HumidityAverage IS NULL OR c.HumidityMin IS NULL OR c.HumidityMax IS NULL))
        THROW 51000, 'A HumidityDistribution channel needs Average, Min and Max.', 1;
    IF EXISTS (SELECT 1 FROM #NewCh WHERE HumidityMin > HumidityMax)
        THROW 51000, 'Min must not be greater than Max.', 1;

    BEGIN TRANSACTION;

    /* holding the cycle row, so two saves of the same cycle cannot interleave */
    IF NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WITH (UPDLOCK, HOLDLOCK)
                   WHERE OrderDetailsItemId = @OrderDetailsItemId
                     AND CalibrationCycleStartDate = @CalibrationCycleStartDate
                     AND IsDeleted = 0)
        THROW 51000, 'No live calibration cycle starts at that time on this line.', 1;

    /* Each calculation as one canonical text, sent and saved alike - the same columns, types and
       channel order - so "unchanged" is one comparison. */
    DROP TABLE IF EXISTS #Plan;
    SELECT n.Ord, n.CalculationType,
           OldId = o.CalibrationCycleSpecialCalculationId,
           NewSig = (SELECT n.RangeStart, n.RangeEnd, n.ReferenceTemperature, n.ZValue,
                            n.ReferenceTemperatureChannel, n.ReferenceHumidityChannel,
                            Channels = (SELECT c.ChannelNumber, c.F0Minutes, c.NotCalculated, c.GapSeconds,
                                               c.HumidityAverage, c.HumidityMin, c.HumidityMax
                                        FROM #NewCh AS c WHERE c.Ord = n.Ord
                                        ORDER BY c.ChannelNumber
                                        FOR JSON PATH, INCLUDE_NULL_VALUES)
                     FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES),
           OldSig = (SELECT o.RangeStart, o.RangeEnd, o.ReferenceTemperature, o.ZValue,
                            o.ReferenceTemperatureChannel, o.ReferenceHumidityChannel,
                            Channels = (SELECT c.ChannelNumber, c.F0Minutes, c.NotCalculated, c.GapSeconds,
                                               c.HumidityAverage, c.HumidityMin, c.HumidityMax
                                        FROM dbo.CalibrationCycleSpecialCalculationChannels AS c
                                        WHERE c.CalibrationCycleSpecialCalculationId = o.CalibrationCycleSpecialCalculationId
                                        ORDER BY c.ChannelNumber
                                        FOR JSON PATH, INCLUDE_NULL_VALUES)
                     FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES),
           NoChange = CAST(0 AS BIT)
    INTO #Plan
    FROM #New AS n
    LEFT JOIN dbo.CalibrationCycleSpecialCalculations AS o WITH (UPDLOCK, HOLDLOCK)
      ON o.OrderDetailsItemId = @OrderDetailsItemId
     AND o.CalibrationCycleStartDate = @CalibrationCycleStartDate
     AND o.CalculationType = n.CalculationType
     AND o.IsDeleted = 0;

    UPDATE #Plan SET NoChange = 1 WHERE OldId IS NOT NULL AND NewSig = OldSig;

    /* MBA-1030: the results of a report under correction are locked; an unchanged re-save still passes */
    IF @Apply = 1 AND EXISTS (SELECT 1 FROM #Plan WHERE NoChange = 0)
        EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

    IF @Apply = 1 AND EXISTS (SELECT 1 FROM #Plan WHERE NoChange = 0)
    BEGIN
        UPDATE s
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        FROM dbo.CalibrationCycleSpecialCalculations AS s
        JOIN #Plan AS p ON p.OldId = s.CalibrationCycleSpecialCalculationId
        WHERE p.NoChange = 0;

        /* MERGE, not INSERT: its OUTPUT can name the source row, which ties each new id to its channels */
        DECLARE @Map TABLE (Ord INT NOT NULL, Id INT NOT NULL);
        MERGE dbo.CalibrationCycleSpecialCalculations AS t
        USING (SELECT n.* FROM #New AS n JOIN #Plan AS p ON p.Ord = n.Ord WHERE p.NoChange = 0) AS s
           ON 1 = 0
        WHEN NOT MATCHED THEN
            INSERT (OrderDetailsItemId, CalibrationCycleStartDate, CalculationType, RangeStart, RangeEnd,
                    ReferenceTemperature, ZValue, ReferenceTemperatureChannel, ReferenceHumidityChannel,
                    CreatedByUserId)
            VALUES (@OrderDetailsItemId, @CalibrationCycleStartDate, s.CalculationType, s.RangeStart, s.RangeEnd,
                    s.ReferenceTemperature, s.ZValue, s.ReferenceTemperatureChannel, s.ReferenceHumidityChannel,
                    @UserId)
        OUTPUT s.Ord, inserted.CalibrationCycleSpecialCalculationId INTO @Map (Ord, Id);

        INSERT dbo.CalibrationCycleSpecialCalculationChannels
              (CalibrationCycleSpecialCalculationId, ChannelNumber, F0Minutes, NotCalculated, GapSeconds,
               HumidityAverage, HumidityMin, HumidityMax)
        SELECT m.Id, c.ChannelNumber, c.F0Minutes, c.NotCalculated, c.GapSeconds,
               c.HumidityAverage, c.HumidityMin, c.HumidityMax
        FROM #NewCh AS c
        JOIN @Map AS m ON m.Ord = c.Ord;
    END;

    COMMIT TRANSACTION;

    SELECT Outcome = CASE WHEN p.NoChange = 1 THEN N'NoChange'
                          WHEN @Apply = 1     THEN N'Saved'
                          ELSE N'WouldSave' END,
           p.CalculationType
    FROM #Plan AS p
    ORDER BY p.CalculationType;
END;
GO
