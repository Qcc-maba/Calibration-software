SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationSamples                                                    MBA-1012 6a
    ---------------------------------------------------------------------------------------------
    Copies a chunk of a station session's scans into dbo.CalibrationSamples. The station page sends
    them as VCT's GetSamples gives them (about 1 MB per call), continuously while online and again
    at Send, so most chunks arrive more than once: only rows that are not stored yet are inserted,
    and nothing stored is ever changed. Design: Jira MBA-1012 38930.

    @Samples  JSON array, one object per scan:
        {"session": "2026-12-14T08-00-00", "seq": 1234,
         "logger": "21-337", "serial": "FLUKE,2625A",
         "time": "2026-12-14T10:00:00.500", "utc": "2026-12-14T08:00:00.500Z",
         "channels": [{"ch": 11, "sensor": "31-98", "raw": 22.1, "value": 22.2336,
                       "units": "Celsius", "flag": null}, ...]}
        session, seq, logger, time, utc and channels are required; serial, sensor, raw, value,
        units and flag may be null. time is the station's wall clock (no zone); utc must end in Z.
        A channel needs a raw value or a flag (D or M).

    Answer (criterion 10: what the station sent is compared with what the server holds):
        one row - Received (channel rows sent), Inserted (or WouldInsert with @Apply = 0),
        AlreadyThere (stored with the same raw value, value and flag), Conflicts (stored with a
        different raw value, value or flag - the stored row is kept), and ConflictSamples, a JSON
        array of up to 20 of them, sent and stored side by side, Relinked (devices already sent whose report was
        linked again because these scans fell in their cycles, or whose earlier relink had failed - review of
        #131), RelinkFailed (marked NeedsRelink; a later call tries them again) and RelinksGivenUp (links
        that used all 8 tries, left for someone to look at). One result set only: Prisma's $queryRaw reads the
        first one.
        A row sent twice in one chunk counts once.

    Refused with THROW 51000: an unknown user, malformed JSON, a missing or malformed required field,
    a time with a zone or a utc without one, an unknown flag, a channel with neither a value nor a flag.

    @Apply  0 (default) writes nothing and answers what would happen; 1 inserts.
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationSamples
    @LoggedInUserEmail NVARCHAR(255),
    @Samples           NVARCHAR(MAX),
    @Apply             BIT = 0
/*
EXEC dbo.SaveCalibrationSamples @LoggedInUserEmail = N'ezequiel_lo@mba.co.il', @Apply = 0,
    @Samples = N'[{"session":"S","seq":5,"logger":"21-337","serial":"FLUKE,2625A",
                  "time":"2026-12-14T10:00:00.500","utc":"2026-12-14T08:00:00.500Z",
                  "channels":[{"ch":11,"sensor":"31-98","raw":22.1,"value":22.2336,"units":"Celsius","flag":null}]}]'
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @Samples IS NULL OR ISJSON(@Samples) = 0 OR LEFT(LTRIM(REPLACE(REPLACE(REPLACE(@Samples, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')), 1) <> N'['
        THROW 51000, 'Samples must be a JSON array.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Samples) AS e WHERE e.[type] <> 5)
        THROW 51000, 'Every scan must be a JSON object.', 1;

    /* ---- as sent, read as text and converted here, so a bad value gets its own refusal ------ */
    DROP TABLE IF EXISTS #Sent;
    SELECT s.SessionId, s.SeqText, s.LoggerKey, s.LoggerSerial, s.TimeText, s.UtcText,
           ChannelsType = c.[type], c.[value] AS ChannelJson
    INTO #Sent
    FROM OPENJSON(@Samples) AS e
    CROSS APPLY OPENJSON(e.[value])
         WITH (SessionId    NVARCHAR(100) N'$.session',
               SeqText      NVARCHAR(100) N'$.seq',
               LoggerKey    NVARCHAR(100) N'$.logger',
               LoggerSerial NVARCHAR(100) N'$.serial',
               TimeText     NVARCHAR(100) N'$.time',
               UtcText      NVARCHAR(100) N'$.utc',
               Channels     NVARCHAR(MAX) N'$.channels' AS JSON) AS s
    OUTER APPLY OPENJSON(s.Channels) AS c;

    IF EXISTS (SELECT 1 FROM #Sent WHERE NULLIF(LTRIM(RTRIM(SessionId)), N'') IS NULL OR LEN(SessionId) > 64
                                      OR NULLIF(LTRIM(RTRIM(LoggerKey)), N'') IS NULL OR LEN(LoggerKey) > 64
                                      OR LEN(LoggerSerial) > 64)
        THROW 51000, 'Every scan needs a session and a logger (at most 64 characters each).', 1;
    IF EXISTS (SELECT 1 FROM #Sent WHERE TRY_CONVERT(BIGINT, SeqText) IS NULL)
        THROW 51000, 'Every scan needs its seq as a whole number.', 1;
    IF EXISTS (SELECT 1 FROM #Sent WHERE ChannelJson IS NULL OR ChannelsType <> 5)
        THROW 51000, 'Every scan needs a list of channel objects.', 1;
    IF EXISTS (SELECT 1 FROM #Sent
               WHERE RTRIM(TimeText) LIKE N'%[Zz]' OR RTRIM(TimeText) LIKE N'%[-+][0-9][0-9]:[0-9][0-9]'
                  OR TimeText NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                  OR TRY_CONVERT(DATETIME2(3), TimeText, 126) IS NULL)
        THROW 51000, 'time is the station''s wall clock: yyyy-mm-ddThh:mi:ss.mmm without a zone.', 1;
    IF EXISTS (SELECT 1 FROM #Sent
               WHERE RTRIM(UtcText) NOT LIKE N'%Z'
                  OR UtcText NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                  OR TRY_CONVERT(DATETIME2(3), LEFT(RTRIM(UtcText), LEN(RTRIM(UtcText)) - 1), 126) IS NULL)
        THROW 51000, 'utc must be yyyy-mm-ddThh:mi:ss.mmmZ.', 1;

    DROP TABLE IF EXISTS #Channels;
    SELECT LoggerKey     = LTRIM(RTRIM(s.LoggerKey)) COLLATE DATABASE_DEFAULT,
           ScanTimeUtc   = TRY_CONVERT(DATETIME2(3), LEFT(RTRIM(s.UtcText), LEN(RTRIM(s.UtcText)) - 1), 126),
           ChannelText   = j.ChannelText,
           ScanTimeLocal = TRY_CONVERT(DATETIME2(3), s.TimeText, 126),
           LoggerSerial  = NULLIF(LTRIM(RTRIM(s.LoggerSerial)), N'') COLLATE DATABASE_DEFAULT,
           SensorMabaId  = NULLIF(LTRIM(RTRIM(j.SensorText)), N'') COLLATE DATABASE_DEFAULT,
           j.RawText, j.ValueText,
           Units         = NULLIF(LTRIM(RTRIM(j.UnitsText)), N'') COLLATE DATABASE_DEFAULT,
           Flag          = NULLIF(LTRIM(RTRIM(j.FlagText)), N'') COLLATE DATABASE_DEFAULT,
           SessionId     = LTRIM(RTRIM(s.SessionId)) COLLATE DATABASE_DEFAULT,
           Seq           = TRY_CONVERT(BIGINT, s.SeqText)
    INTO #Channels
    FROM #Sent AS s
    CROSS APPLY OPENJSON(s.ChannelJson)
         WITH (ChannelText NVARCHAR(100) N'$.ch',
               SensorText  NVARCHAR(100) N'$.sensor',
               RawText     NVARCHAR(100) N'$.raw',
               ValueText   NVARCHAR(100) N'$.value',
               UnitsText   NVARCHAR(100) N'$.units',
               FlagText    NVARCHAR(100) N'$.flag') AS j;

    IF EXISTS (SELECT 1 FROM #Channels WHERE TRY_CONVERT(SMALLINT, ChannelText) IS NULL)
        THROW 51000, 'Every channel needs its number (ch).', 1;
    IF EXISTS (SELECT 1 FROM #Channels
               WHERE (RawText IS NOT NULL AND TRY_CONVERT(FLOAT, RawText) IS NULL)
                  OR (ValueText IS NOT NULL AND TRY_CONVERT(FLOAT, ValueText) IS NULL))
        THROW 51000, 'raw and value must be numbers.', 1;
    IF EXISTS (SELECT 1 FROM #Channels WHERE Flag IS NOT NULL AND Flag NOT IN (N'D', N'M'))
        THROW 51000, 'flag is D (disconnected) or M (missing from the reply).', 1;
    IF EXISTS (SELECT 1 FROM #Channels WHERE Flag IS NULL AND RawText IS NULL)
        THROW 51000, 'A channel needs a raw value or a flag.', 1;
    IF EXISTS (SELECT 1 FROM #Channels WHERE LEN(SensorMabaId) > 50 OR LEN(Units) > 30)
        THROW 51000, 'sensor is at most 50 characters and units at most 30.', 1;

    /* One row per key: a scan sent twice in one chunk counts once (the lowest seq wins). */
    DROP TABLE IF EXISTS #Rows;
    SELECT LoggerKey, ScanTimeUtc, Channel, ScanTimeLocal, LoggerSerial, SensorMabaId, RawValue, Value,
           Units, Flag = CAST(Flag AS CHAR(1)), SessionId, Seq
    INTO #Rows
    FROM (SELECT c.LoggerKey, c.ScanTimeUtc, Channel = TRY_CONVERT(SMALLINT, c.ChannelText), c.ScanTimeLocal,
                 c.LoggerSerial, c.SensorMabaId, RawValue = TRY_CONVERT(FLOAT, c.RawText),
                 Value = TRY_CONVERT(FLOAT, c.ValueText), c.Units, c.Flag, c.SessionId, c.Seq,
                 RowNo = ROW_NUMBER() OVER (PARTITION BY c.LoggerKey, c.ScanTimeUtc, TRY_CONVERT(SMALLINT, c.ChannelText)
                                            ORDER BY c.Seq)
          FROM #Channels AS c) AS d
    WHERE d.RowNo = 1;

    DECLARE @Received INT = (SELECT COUNT(*) FROM #Rows);

    /* The check and the insert under one lock, so two uploads of the same chunk cannot both insert. */
    BEGIN TRANSACTION;

    DROP TABLE IF EXISTS #Compared;
    SELECT r.*, Outcome = CASE WHEN x.LoggerKey IS NULL THEN 'New'
                               WHEN EXISTS (SELECT r.RawValue, r.Value, r.Flag INTERSECT SELECT x.RawValue, x.Value, x.Flag)
                                    THEN 'Same'
                               ELSE 'Conflict' END,
           StoredRaw = x.RawValue, StoredValue = x.Value, StoredFlag = x.Flag
    INTO #Compared
    FROM #Rows AS r
    LEFT JOIN dbo.CalibrationSamples AS x WITH (UPDLOCK, HOLDLOCK)
           ON x.LoggerKey = r.LoggerKey AND x.ScanTimeUtc = r.ScanTimeUtc AND x.Channel = r.Channel;

    IF @Apply = 1
    BEGIN
        INSERT INTO dbo.CalibrationSamples
               (LoggerKey, ScanTimeUtc, Channel, ScanTimeLocal, LoggerSerial, SensorMabaId, RawValue, Value,
                Units, Flag, SessionId, Seq, CreatedBy)
        SELECT LoggerKey, ScanTimeUtc, Channel, ScanTimeLocal, LoggerSerial, SensorMabaId, RawValue, Value,
               Units, Flag, SessionId, Seq, @UserId
        FROM #Compared
        WHERE Outcome = 'New';
    END

    COMMIT TRANSACTION;

    /* Review of #131: a report sent before these scans arrived gets their loggers' ranges added, within the windows
       its Send froze (never removing any). Only devices already sent (dbo.CalibrationReportSampleLinks) whose
       windows hold a scan just stored, and devices whose relink is due again. A failed relink is retried by a
       later call, at most 8 times with back-off: the samples are stored either way - unless the caller runs
       this inside its own transaction, which then gets the error. */
    DECLARE @Relinked INT = 0, @RelinkFailed INT = 0, @TranCountAtStart INT = @@TRANCOUNT;
    DECLARE @NewFrom DATETIME2(3), @NewTo DATETIME2(3);
    SELECT @NewFrom = MIN(ScanTimeUtc), @NewTo = MAX(ScanTimeUtc) FROM #Compared WHERE Outcome = 'New';
    IF @Apply = 1 AND (@NewFrom IS NOT NULL
                       OR EXISTS (SELECT 1 FROM dbo.CalibrationReportSampleLinks WHERE NeedsRelink = 1 AND RelinkAttempts < 8))
    BEGIN
        /* the devices whose frozen Send windows (UTC) hold a scan just stored, and the ones whose relink is due
           again: at most 8 tries, 2^attempts minutes apart (review of #131) */
        /* Frozen 0: the Send's own refresh never finished, so nothing was frozen yet - done as the Send would */
        DECLARE @RelinkItems TABLE (OrderDetailsItemId INT PRIMARY KEY, MbaReportNumber NVARCHAR(50), RequestedBy INT, Frozen BIT);
        INSERT INTO @RelinkItems (OrderDetailsItemId, MbaReportNumber, RequestedBy, Frozen)
        SELECT l.OrderDetailsItemId, l.MbaReportNumber, l.RequestedBy, CASE WHEN l.Windows IS NULL THEN 0 ELSE 1 END
        FROM dbo.CalibrationReportSampleLinks AS l
        WHERE (l.NeedsRelink = 1 AND l.RelinkAttempts < 8
               AND (l.LastRelinkAttemptUtc IS NULL
                    OR l.LastRelinkAttemptUtc < DATEADD(MINUTE, -POWER(2, l.RelinkAttempts), SYSUTCDATETIME())))
           /* the frozen span by index first (review of #131), the windows' JSON only for the few left */
           OR (@NewFrom IS NOT NULL AND l.WindowsToUtc >= @NewFrom AND l.WindowsFromUtc <= @NewTo AND ISJSON(l.Windows) = 1
               AND EXISTS (SELECT 1
                           FROM OPENJSON(l.Windows) WITH (FromUtc DATETIME2(3) N'$.fromUtc', ToUtc DATETIME2(3) N'$.toUtc') AS w
                           WHERE w.FromUtc <= @NewTo AND w.ToUtc >= @NewFrom
                             AND EXISTS (SELECT 1 FROM #Compared AS n
                                         WHERE n.Outcome = 'New' AND n.ScanTimeUtc BETWEEN w.FromUtc AND w.ToUtc
                                           /* only scans of the sensors the Send used can add a range (review of #131) */
                                           AND ISJSON(l.Sensors) = 1
                                           AND n.SensorMabaId IN (SELECT LTRIM(RTRIM(j.[value])) COLLATE DATABASE_DEFAULT
                                                                  FROM OPENJSON(l.Sensors) AS j))));

        DROP TABLE IF EXISTS #Linked;
        CREATE TABLE #Linked (LoggerKey NVARCHAR(64) COLLATE DATABASE_DEFAULT NOT NULL, FromUtc DATETIME2(3) NOT NULL, ToUtc DATETIME2(3) NOT NULL);
        DECLARE @Item INT, @Report NVARCHAR(50), @SentBy INT, @Frozen BIT, @Replace BIT;
        DECLARE relink CURSOR LOCAL FAST_FORWARD FOR SELECT OrderDetailsItemId, MbaReportNumber, RequestedBy, Frozen FROM @RelinkItems;
        OPEN relink;
        FETCH NEXT FROM relink INTO @Item, @Report, @SentBy, @Frozen;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                TRUNCATE TABLE #Linked;
                /* added to the Send's frozen windows, as the user who sent the report (review of #131) */
                SET @Replace = CASE WHEN @Frozen = 1 THEN 0 ELSE 1 END;
                EXEC dbo.RefreshCalibrationReportSampleRanges @OrderDetailsItemId = @Item, @MbaReportNumber = @Report,
                     @UserId = @SentBy, @Apply = 1, @Replace = @Replace;
                SET @Relinked += 1;
            END TRY
            BEGIN CATCH
                /* Review of #131. Called on its own (the app): only the relink's own transaction is rolled back, the
                   samples committed above stay, and the device is marked to be relinked by the next call. Inside a
                   caller's transaction a rollback would take the caller's work with it: the error goes to the caller. */
                IF @TranCountAtStart > 0 THROW;
                IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
                UPDATE dbo.CalibrationReportSampleLinks
                SET NeedsRelink = 1, RelinkAttempts = RelinkAttempts + 1, LastRelinkAttemptUtc = SYSUTCDATETIME()
                WHERE OrderDetailsItemId = @Item;
                SET @RelinkFailed += 1;
            END CATCH
            FETCH NEXT FROM relink INTO @Item, @Report, @SentBy, @Frozen;
        END
        CLOSE relink;
        DEALLOCATE relink;
    END

    SELECT Received     = @Received,
           Inserted     = CASE WHEN @Apply = 1 THEN (SELECT COUNT(*) FROM #Compared WHERE Outcome = 'New') ELSE 0 END,
           WouldInsert  = CASE WHEN @Apply = 1 THEN 0 ELSE (SELECT COUNT(*) FROM #Compared WHERE Outcome = 'New') END,
           AlreadyThere = (SELECT COUNT(*) FROM #Compared WHERE Outcome = 'Same'),
           Conflicts    = (SELECT COUNT(*) FROM #Compared WHERE Outcome = 'Conflict'),
           Relinked     = @Relinked,
           RelinkFailed = @RelinkFailed,
           /* review of #131: links that used all their tries and are left unlinked - for someone to look at */
           RelinksGivenUp = (SELECT COUNT(*) FROM dbo.CalibrationReportSampleLinks WHERE NeedsRelink = 1 AND RelinkAttempts >= 8),
           ConflictSamples =
               (SELECT TOP (20) logger = LoggerKey, utc = CONVERT(VARCHAR(23), ScanTimeUtc, 126) + 'Z', ch = Channel,
                       sentRaw = RawValue, sentValue = Value, sentFlag = Flag,
                       storedRaw = StoredRaw, storedValue = StoredValue, storedFlag = StoredFlag,
                       session = SessionId, seq = Seq
                FROM #Compared WHERE Outcome = 'Conflict'
                ORDER BY LoggerKey, ScanTimeUtc, Channel
                FOR JSON PATH, INCLUDE_NULL_VALUES);
END
GO
