-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index on dbo.CalibrationCycleMarkers needs them, and so does every
   procedure that writes the table, which keeps the settings it was created with. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.SaveCalibrationCycleMarkers                                                        MBA-983
    ---------------------------------------------------------------------------------------------
    Saves one chamber cycle's markers as a whole, in one transaction: the set sent replaces the set
    saved. Markers are saved with the cycle so a reload or re-opening the order shows them again, and
    the per-type results on the Summary screen and in the report stay the same (Jira 38416, 38479).
    A cycle may hold several markers of every type but Calibration (Nofar, 38499).

    Deploy dbo.CalibrationCycleMarkers.table.sql first (its 38499 upgrade): on the old table a second
    marker of a type, or a PeakMode beyond Stabilization, fails on its index or check with a raw
    2601 / 547 instead of the 51000 messages below, which the app maps.

    @OrderDetailsItemId + @CalibrationCycleStartDate  the cycle (the key of dbo.CalibrationCycles;
            cycles have no id). It must exist and be live, so a new cycle is saved first.

    @Markers  JSON array; [] clears the cycle's markers. One object per marker:
        {"Type": "Stabilization",
         "Time1": "2026-11-20T07:58:00.000Z", "Time2": "2026-11-20T08:00:00.000Z", "Time3": null,
         "PeakMode": "Overshoot",
         "Min": 19.8, "Max": 20.4, "Average": 20.1,
         "SecondaryMin": null, "SecondaryMax": null, "SecondaryAverage": null}
        Type      Calibration | Stabilization | DoorOpening | PowerFailure | General
        Time1-3   the lines, in UTC like the cycle's start, as yyyy-mm-ddThh:mi:ss[.mmm]Z
                  (MBA-1020). A time without the Z, or with +hh:mm, is refused: until 2026-12 the
                  app sent the station's wall-clock time with no zone, and such a time must not be
                  stored as UTC. As many as the type has
                  (Calibration, Stabilization 2; DoorOpening, PowerFailure 3; General 1 or 2)
        PeakMode  Overshoot | Undershoot, on Stabilization, DoorOpening, PowerFailure and a
                  two-line General (38499); null = not chosen yet
        Min, Max, Average (+ Secondary* for the RH value of a Temperature + RH cycle)
                  the results the app calculated from the readings of the marker's results range.
                  A one-line General marker has none. Optional: a marker placed where there are no
                  readings has none either.
        Absent keys read as null. Key names are checked exactly, so a misspelled key is refused
        rather than read as absent.

    Rules (Nofar, MBA-983, 38474 and 38499), refused with THROW 51000:
        - one Calibration marker per cycle; any number of the other types, but never two of one
          type on the same lines;
        - the type's number of lines, strictly in time order;
        - every Stabilization end may be at the Calibration start but not after it;
        - PeakMode not on Calibration nor on a one-line General; no results on a one-line General;
          Min <= Max.
    Also refused: an unknown user, a cycle that does not exist or is deleted, malformed JSON, a time
    or a result that does not convert.

    The report lock (dbo.SetCalibrationRemarksLock) is not checked, as it is not for the cycle's
    point values: the graph screen saves both the same way.

    @Apply  0 (default) writes nothing and returns the set as it would be saved; 1 saves.
    Saving the same set again writes nothing (Outcome NoChange).

    One result set: one row per marker - Outcome (WouldSave | Saved | NoChange), MarkerType,
    Time1, Time2, Time3, PeakMode and the six results. An empty set returns no rows.

    MBA-1030: refuses (55001, dbo.ThrowIfReportResultsLocked) a change to the markers (an unchanged re-save passes) while the report is being
    updated (an Open dbo.CalibrationReportRevision).
*/
CREATE OR ALTER PROCEDURE dbo.SaveCalibrationCycleMarkers
    @LoggedInUserEmail         NVARCHAR(255),
    @OrderDetailsItemId        INT,
    @CalibrationCycleStartDate DATETIME2(0),
    @Markers                   NVARCHAR(MAX),
    @Apply                     BIT = 0
/*
EXEC dbo.SaveCalibrationCycleMarkers
    @LoggedInUserEmail = N'ezequiel_lo@mba.co.il', @OrderDetailsItemId = 3077,
    @CalibrationCycleStartDate = '2026-10-20 06:00:00',
    @Markers = N'[{"Type":"Calibration","Time1":"2026-10-20T07:00:00Z","Time2":"2026-10-20T07:30:00Z",
                   "Min":19.9,"Max":20.2,"Average":20.05}]',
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
    IF @Markers IS NULL OR ISJSON(@Markers) = 0 OR LEFT(LTRIM(REPLACE(REPLACE(REPLACE(@Markers, NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')), 1) <> N'['
        THROW 51000, 'Markers must be a JSON array.', 1;
    IF EXISTS (SELECT 1 FROM OPENJSON(@Markers) AS e WHERE e.[type] <> 5)
        THROW 51000, 'Every marker must be a JSON object.', 1;
    /* JSON paths are case-sensitive: a misspelled key would silently read as absent */
    IF EXISTS (SELECT 1 FROM OPENJSON(@Markers) AS e
               CROSS APPLY OPENJSON(e.[value]) AS k
               WHERE k.[key] COLLATE Latin1_General_100_BIN2
                     NOT IN (N'Type', N'Time1', N'Time2', N'Time3', N'PeakMode', N'Min', N'Max', N'Average',
                             N'SecondaryMin', N'SecondaryMax', N'SecondaryAverage'))
        THROW 51000, 'Unknown key in a marker: only Type, Time1-3, PeakMode, Min, Max, Average and Secondary* are read.', 1;

    /* ---- the set as sent ------------------------------------------------------------------- */
    /* Read as text, then converted here: a value that does not convert gets a refusal of its own
       instead of a raw conversion error, and a time zone is refused instead of dropped. */
    DROP TABLE IF EXISTS #Sent;
    SELECT j.*
    INTO #Sent
    FROM OPENJSON(@Markers) AS e
    CROSS APPLY OPENJSON(e.[value])
         WITH (MarkerType            NVARCHAR(20)  N'$.Type',
               Time1                 NVARCHAR(100) N'$.Time1',
               Time2                 NVARCHAR(100) N'$.Time2',
               Time3                 NVARCHAR(100) N'$.Time3',
               PeakMode              NVARCHAR(10)  N'$.PeakMode',
               MinValue              NVARCHAR(100) N'$.Min',
               MaxValue              NVARCHAR(100) N'$.Max',
               AverageValue          NVARCHAR(100) N'$.Average',
               SecondaryMinValue     NVARCHAR(100) N'$.SecondaryMin',
               SecondaryMaxValue     NVARCHAR(100) N'$.SecondaryMax',
               SecondaryAverageValue NVARCHAR(100) N'$.SecondaryAverage') AS j;

    /* MBA-1020: times are UTC and must say so with a Z; the Z is dropped before the conversion */
    IF EXISTS (SELECT 1 FROM #Sent AS s
               CROSS APPLY (VALUES (RTRIM(s.Time1)), (RTRIM(s.Time2)), (RTRIM(s.Time3))) AS t(v)
               WHERE t.v IS NOT NULL AND t.v NOT LIKE N'%[Zz]')
        THROW 51000, 'Times are UTC: send them as yyyy-mm-ddThh:mi:ss.mmmZ (with the Z, no +hh:mm).', 1;
    UPDATE #Sent SET Time1 = LEFT(RTRIM(Time1), LEN(RTRIM(Time1)) - 1) WHERE Time1 IS NOT NULL;
    UPDATE #Sent SET Time2 = LEFT(RTRIM(Time2), LEN(RTRIM(Time2)) - 1) WHERE Time2 IS NOT NULL;
    UPDATE #Sent SET Time3 = LEFT(RTRIM(Time3), LEN(RTRIM(Time3)) - 1) WHERE Time3 IS NOT NULL;
    IF EXISTS (SELECT 1 FROM #Sent AS s
               CROSS APPLY (VALUES (s.Time1), (s.Time2), (s.Time3)) AS t(v)
               WHERE t.v IS NOT NULL
                 AND (t.v NOT LIKE N'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]%'
                      /* a time alone ("10:00") would convert to 1900-01-01 */
                      OR TRY_CONVERT(DATETIME2(3), t.v, 126) IS NULL))
        THROW 51000, 'A time is not a valid date and time: send yyyy-mm-ddThh:mi:ss.mmmZ.', 1;
    IF EXISTS (SELECT 1 FROM #Sent AS s
               CROSS APPLY (VALUES (s.MinValue), (s.MaxValue), (s.AverageValue),
                                   (s.SecondaryMinValue), (s.SecondaryMaxValue), (s.SecondaryAverageValue)) AS n(v)
               WHERE n.v IS NOT NULL
                 AND COALESCE(TRY_CONVERT(DECIMAL(18,6), n.v), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, n.v))) IS NULL)
        THROW 51000, 'Min, Max, Average and Secondary* must be numbers.', 1;

    DROP TABLE IF EXISTS #New;
    SELECT MarkerType            = NULLIF(LTRIM(RTRIM(s.MarkerType)), N'') COLLATE DATABASE_DEFAULT,
           Time1                 = TRY_CONVERT(DATETIME2(3), s.Time1, 126),
           Time2                 = TRY_CONVERT(DATETIME2(3), s.Time2, 126),
           Time3                 = TRY_CONVERT(DATETIME2(3), s.Time3, 126),
           PeakMode              = NULLIF(LTRIM(RTRIM(s.PeakMode)), N'') COLLATE DATABASE_DEFAULT,
           MinValue              = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.MinValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.MinValue))),
           MaxValue              = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.MaxValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.MaxValue))),
           AverageValue          = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.AverageValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.AverageValue))),
           SecondaryMinValue     = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.SecondaryMinValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.SecondaryMinValue))),
           SecondaryMaxValue     = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.SecondaryMaxValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.SecondaryMaxValue))),
           SecondaryAverageValue = COALESCE(TRY_CONVERT(DECIMAL(18,6), s.SecondaryAverageValue), TRY_CONVERT(DECIMAL(18,6), TRY_CONVERT(FLOAT, s.SecondaryAverageValue)))
    INTO #New
    FROM #Sent AS s;

    /* compared in binary so that "calibration" is refused, not stored in another spelling */
    IF EXISTS (SELECT 1 FROM #New
               WHERE MarkerType IS NULL
                  OR MarkerType COLLATE Latin1_General_100_BIN2
                     NOT IN (N'Calibration', N'Stabilization', N'DoorOpening', N'PowerFailure', N'General'))
        THROW 51000, 'Type must be Calibration, Stabilization, DoorOpening, PowerFailure or General.', 1;
    IF (SELECT COUNT(*) FROM #New WHERE MarkerType = N'Calibration') > 1
        THROW 51000, 'One Calibration marker per cycle.', 1;
    /* a double-submitted marker: the Summary screen and the report would count it twice (review of
       #81). GROUP BY treats two NULL lines as equal. */
    IF EXISTS (SELECT 1 FROM #New GROUP BY MarkerType, Time1, Time2, Time3 HAVING COUNT(*) > 1)
        THROW 51000, 'Two markers of one type on the same lines.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE Time1 IS NULL)
        THROW 51000, 'Every marker needs Time1.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE (MarkerType IN (N'Calibration', N'Stabilization') AND (Time2 IS NULL OR Time3 IS NOT NULL))
                  OR (MarkerType IN (N'DoorOpening', N'PowerFailure')  AND (Time2 IS NULL OR Time3 IS NULL))
                  OR (MarkerType = N'General'                          AND Time3 IS NOT NULL))
        THROW 51000, 'Wrong number of lines: Calibration and Stabilization have 2, DoorOpening and PowerFailure 3, General 1 or 2.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE Time1 >= Time2 OR Time2 >= Time3)
        THROW 51000, 'The lines of a marker must be in time order.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE PeakMode IS NOT NULL
                 AND (   PeakMode COLLATE Latin1_General_100_BIN2 NOT IN (N'Overshoot', N'Undershoot')
                      OR MarkerType = N'Calibration'
                      OR (MarkerType = N'General' AND Time2 IS NULL)))
        THROW 51000, 'PeakMode is Overshoot or Undershoot, on Stabilization, DoorOpening, PowerFailure or a two-line General marker.', 1;
    IF EXISTS (SELECT 1 FROM #New
               WHERE MarkerType = N'General' AND Time2 IS NULL
                 AND COALESCE(MinValue, MaxValue, AverageValue,
                              SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue) IS NOT NULL)
        THROW 51000, 'A one-line General marker is a visual mark only: it has no results.', 1;
    IF EXISTS (SELECT 1 FROM #New WHERE MinValue > MaxValue OR SecondaryMinValue > SecondaryMaxValue)
        THROW 51000, 'Min must not be greater than Max.', 1;
    IF EXISTS (SELECT 1 FROM #New AS s
               JOIN #New AS c ON c.MarkerType = N'Calibration'
               WHERE s.MarkerType = N'Stabilization' AND s.Time2 > c.Time1)
        THROW 51000, 'A Stabilization marker must end at or before the Calibration marker starts.', 1;

    BEGIN TRANSACTION;

    /* holding the cycle row, so two saves of the same cycle cannot interleave */
    IF NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles WITH (UPDLOCK, HOLDLOCK)
                   WHERE OrderDetailsItemId = @OrderDetailsItemId
                     AND CalibrationCycleStartDate = @CalibrationCycleStartDate
                     AND IsDeleted = 0)
        THROW 51000, 'No live calibration cycle starts at that time on this line.', 1;

    DROP TABLE IF EXISTS #Old;
    SELECT m.CalibrationCycleMarkerId, m.MarkerType, m.Time1, m.Time2, m.Time3, m.PeakMode,
           m.MinValue, m.MaxValue, m.AverageValue,
           m.SecondaryMinValue, m.SecondaryMaxValue, m.SecondaryAverageValue
    INTO #Old
    FROM dbo.CalibrationCycleMarkers AS m WITH (UPDLOCK, HOLDLOCK)
    WHERE m.OrderDetailsItemId = @OrderDetailsItemId
      AND m.CalibrationCycleStartDate = @CalibrationCycleStartDate
      AND m.IsDeleted = 0;

    /* Compared as multisets: with several markers of one type, two sets of the same size can share
       every distinct row and still differ in how often each occurs, which a plain EXCEPT misses.
       GROUP BY and EXCEPT both treat two NULLs as equal. */
    DECLARE @NoChange BIT =
        CASE WHEN NOT EXISTS (SELECT MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                     SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue, COUNT(*)
                              FROM #New
                              GROUP BY MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                       SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue
                              EXCEPT
                              SELECT MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                     SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue, COUNT(*)
                              FROM #Old
                              GROUP BY MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                       SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue)
              AND NOT EXISTS (SELECT MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                     SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue, COUNT(*)
                              FROM #Old
                              GROUP BY MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                       SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue
                              EXCEPT
                              SELECT MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                     SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue, COUNT(*)
                              FROM #New
                              GROUP BY MarkerType, Time1, Time2, Time3, PeakMode, MinValue, MaxValue, AverageValue,
                                       SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue)
             THEN 1 ELSE 0 END;

    /* MBA-1030: the results of a report under correction are locked; an unchanged re-save still passes */
    IF @Apply = 1 AND @NoChange = 0
        EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

    IF @Apply = 1 AND @NoChange = 0
    BEGIN
        UPDATE m
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        FROM dbo.CalibrationCycleMarkers AS m
        JOIN #Old AS o ON o.CalibrationCycleMarkerId = m.CalibrationCycleMarkerId;

        INSERT dbo.CalibrationCycleMarkers
              (OrderDetailsItemId, CalibrationCycleStartDate, MarkerType, Time1, Time2, Time3, PeakMode,
               MinValue, MaxValue, AverageValue, SecondaryMinValue, SecondaryMaxValue, SecondaryAverageValue,
               CreatedByUserId)
        SELECT @OrderDetailsItemId, @CalibrationCycleStartDate, n.MarkerType, n.Time1, n.Time2, n.Time3, n.PeakMode,
               n.MinValue, n.MaxValue, n.AverageValue, n.SecondaryMinValue, n.SecondaryMaxValue, n.SecondaryAverageValue,
               @UserId
        FROM #New AS n;
    END;

    COMMIT TRANSACTION;

    SELECT Outcome = CASE WHEN @NoChange = 1 THEN N'NoChange'
                          WHEN @Apply = 1    THEN N'Saved'
                          ELSE N'WouldSave' END,
           n.MarkerType, n.Time1, n.Time2, n.Time3, n.PeakMode,
           n.MinValue, n.MaxValue, n.AverageValue,
           n.SecondaryMinValue, n.SecondaryMaxValue, n.SecondaryAverageValue
    FROM #New AS n
    /* a stable order: several markers may share a Time1 */
    ORDER BY n.Time1, n.MarkerType, n.Time2, n.Time3;
END;
GO
