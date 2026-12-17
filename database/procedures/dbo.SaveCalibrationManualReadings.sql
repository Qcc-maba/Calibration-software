SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationManualReadings                                                MBA-634
    ---------------------------------------------------------------------------------------------
    Copies a station's manual chamber readings into dbo.CalibrationManualReadings (see there). The
    station page sends every reading of its session as it stands, each time it copies, so a reading
    arrives many times: it is inserted once, replaced only by a newer version of itself (later
    ChangedUtc; on a tie, the higher Seq of the same session), and otherwise left as it is.

    @Readings: a JSON array, one object per reading -
      {"readingId","orderDetailsItemId","master","channel","point","time","utc","value","corrected",
       "correction","units","deleted","session","seq","changedUtc"}
      time        station local time, 2026-12-17T08:30:00
      utc / changedUtc  instants, 2026-12-17T06:30:00Z (changedUtc: when the station journaled this version)
      deleted     true for a reading deleted on the station (the rest is its last version)
    @Apply  0 (default) writes nothing and answers what it would do.

    Answer, one row: Received, Inserted, Updated, Unchanged (already here, or an older version),
    WouldInsert, WouldUpdate.
    Refused with THROW 51000: an unknown user, input that is not a list of readings, a reading without
    its id, device, master, channel, times, value, session or seq.
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationManualReadings
    @LoggedInUserEmail NVARCHAR(255),
    @Readings          NVARCHAR(MAX),
    @Apply             BIT = 0
/*
EXEC dbo.SaveCalibrationManualReadings @LoggedInUserEmail = N'ezequiel_lo@mba.co.il', @Apply = 0, @Readings = N'[
 {"readingId":"r-1","orderDetailsItemId":3077,"master":"31-98","channel":1,"point":"P1","time":"2026-12-17T08:30:00",
  "utc":"2026-12-17T06:30:00Z","value":20.0,"corrected":19.82,"correction":"certificate","units":"°C","deleted":false,
  "session":"20261217-083000","seq":12,"changedUtc":"2026-12-17T06:30:02.123Z"}]'
*/
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): dbo.Users.Email is not unique (see dbo.SaveCalibrationCycleSettings) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF ISJSON(@Readings) = 0 OR LEFT(LTRIM(@Readings), 1) <> N'['
        THROW 51000, 'Readings must be a JSON list.', 1;

    DROP TABLE IF EXISTS #In;
    SELECT
        ReadingId          = LTRIM(RTRIM(j.readingId)),
        OrderDetailsItemId = j.orderDetailsItemId,
        MasterMabaId       = LTRIM(RTRIM(j.master)),
        Channel            = j.channel,
        PointName          = j.point,
        ReadingTimeLocal   = TRY_CONVERT(DATETIME2(0), j.[time], 126),
        ReadingTimeUtc     = TRY_CONVERT(DATETIME2(0), REPLACE(j.utc, N'Z', N''), 126),
        RawValue           = j.value,
        Value              = j.corrected,
        Correction         = j.correction,
        Units              = j.units,
        IsDeleted          = CONVERT(BIT, ISNULL(j.deleted, 0)),
        SessionId          = LTRIM(RTRIM(j.session)),
        Seq                = j.seq,
        ChangedUtc         = TRY_CONVERT(DATETIME2(3), REPLACE(j.changedUtc, N'Z', N''), 126)
    INTO #In
    FROM OPENJSON(@Readings)
    WITH (
        readingId          NVARCHAR(64)  '$.readingId',
        orderDetailsItemId INT           '$.orderDetailsItemId',
        master             NVARCHAR(64)  '$.master',
        channel            SMALLINT      '$.channel',
        point              NVARCHAR(100) '$.point',
        [time]             NVARCHAR(40)  '$.time',
        utc                NVARCHAR(40)  '$.utc',
        value              FLOAT         '$.value',
        corrected          FLOAT         '$.corrected',
        correction         VARCHAR(20)   '$.correction',
        units              NVARCHAR(30)  '$.units',
        deleted            BIT           '$.deleted',
        session            NVARCHAR(64)  '$.session',
        seq                BIGINT        '$.seq',
        changedUtc         NVARCHAR(40)  '$.changedUtc'
    ) AS j;

    IF EXISTS (SELECT 1 FROM #In
               WHERE NULLIF(ReadingId, N'') IS NULL OR OrderDetailsItemId IS NULL OR NULLIF(MasterMabaId, N'') IS NULL
                  OR Channel IS NULL OR ReadingTimeLocal IS NULL OR ReadingTimeUtc IS NULL OR RawValue IS NULL
                  OR NULLIF(SessionId, N'') IS NULL OR Seq IS NULL OR ChangedUtc IS NULL)
        THROW 51000, 'Every reading needs readingId, orderDetailsItemId, master, channel, time, utc, value, session, seq and changedUtc.', 1;

    /* one version per reading in a call: the newest */
    DROP TABLE IF EXISTS #Newest;
    SELECT *
    INTO #Newest
    FROM (
        SELECT i.*, Pick = ROW_NUMBER() OVER (PARTITION BY i.ReadingId ORDER BY i.ChangedUtc DESC, i.Seq DESC)
        FROM #In AS i
    ) AS ranked
    WHERE Pick = 1;

    DECLARE @Received INT = (SELECT COUNT(*) FROM #In);
    DECLARE @New INT, @Newer INT;
    SELECT
        @New   = SUM(CASE WHEN t.ReadingId IS NULL THEN 1 ELSE 0 END),
        @Newer = SUM(CASE WHEN t.ReadingId IS NOT NULL
                               AND (n.ChangedUtc > t.ChangedUtc
                                    OR (n.ChangedUtc = t.ChangedUtc AND n.SessionId = t.SessionId AND n.Seq > t.Seq))
                          THEN 1 ELSE 0 END)
    FROM #Newest AS n
    LEFT JOIN dbo.CalibrationManualReadings AS t ON t.ReadingId = n.ReadingId;

    IF @Apply = 0
    BEGIN
        SELECT Received = @Received, Inserted = 0, Updated = 0, Unchanged = @Received - ISNULL(@New, 0) - ISNULL(@Newer, 0),
               WouldInsert = ISNULL(@New, 0), WouldUpdate = ISNULL(@Newer, 0);
        RETURN;
    END

    DECLARE @Done TABLE (Action NVARCHAR(10));
    BEGIN TRANSACTION;
        MERGE dbo.CalibrationManualReadings WITH (HOLDLOCK) AS t
        USING #Newest AS n ON t.ReadingId = n.ReadingId
        WHEN MATCHED AND (n.ChangedUtc > t.ChangedUtc
                          OR (n.ChangedUtc = t.ChangedUtc AND n.SessionId = t.SessionId AND n.Seq > t.Seq)) THEN
            UPDATE SET OrderDetailsItemId = n.OrderDetailsItemId, MasterMabaId = n.MasterMabaId, Channel = n.Channel,
                       PointName = n.PointName, ReadingTimeLocal = n.ReadingTimeLocal, ReadingTimeUtc = n.ReadingTimeUtc,
                       RawValue = n.RawValue, Value = n.Value, Correction = n.Correction, Units = n.Units,
                       IsDeleted = n.IsDeleted, SessionId = n.SessionId, Seq = n.Seq, ChangedUtc = n.ChangedUtc,
                       UpdatedUtc = SYSUTCDATETIME(), UpdatedBy = @UserId
        WHEN NOT MATCHED THEN
            INSERT (ReadingId, OrderDetailsItemId, MasterMabaId, Channel, PointName, ReadingTimeLocal, ReadingTimeUtc,
                    RawValue, Value, Correction, Units, IsDeleted, SessionId, Seq, ChangedUtc, CreatedBy)
            VALUES (n.ReadingId, n.OrderDetailsItemId, n.MasterMabaId, n.Channel, n.PointName, n.ReadingTimeLocal,
                    n.ReadingTimeUtc, n.RawValue, n.Value, n.Correction, n.Units, n.IsDeleted, n.SessionId, n.Seq,
                    n.ChangedUtc, @UserId)
        OUTPUT $action INTO @Done;
    COMMIT TRANSACTION;

    DECLARE @Inserted INT = (SELECT COUNT(*) FROM @Done WHERE Action = N'INSERT');
    DECLARE @Updated INT = (SELECT COUNT(*) FROM @Done WHERE Action = N'UPDATE');
    SELECT Received = @Received, Inserted = @Inserted, Updated = @Updated,
           Unchanged = @Received - @Inserted - @Updated, WouldInsert = 0, WouldUpdate = 0;
END
GO
