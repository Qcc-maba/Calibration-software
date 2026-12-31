-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.ReconcileCancelledServiceCalls                                                 MBA-1073
    ---------------------------------------------------------------------------------------------
    Moves device rows (dbo.OrderDetailsItems) off Priority service calls that were cancelled.

    When Priority cancels a service call (SERVCALLS -> CALLSTATUSES.CANCEL = 'Y') it opens a
    replacement and moves the MABA number (MBA_DOCUMENTS.MBANUM) to it; the cancelled call keeps no
    MBANUM (6 of 6,306 cancelled calls since DOC 2400000 still hold one). stg.MergeOrdersData keys
    device rows on (OrderDetailId, Doc), so the row kept the dead DOC, and every reader by DOC
    (dbo.RefreshPriorityCalibrationStatus, dbo.RecordPriorityStatusEvent, the sender's ownership
    check) looked at the dead call. Priority's own loader repoints by MABA number, so writes to
    Priority were never affected.

    Measured on PROD 2026-12-06: 87 active rows (84 DOCs) of 11,164 on a cancelled call.
      38 have a live replacement: 20 by MABA number, 18 more by device + order document (rows that
         never had a MABA number). Where both keys exist they agree (16 of 16).
         14 were already imported as a second row (the device was listed twice).
         Of the 24 not imported, a replacement is NOT always the same device on the same order
         line (PR #93 review, measured): 7 are; 8 more are the same device on no order line at all
         (ORDI 0 - the import view can never bring them in); 6 are the same device on another
         order (e.g. LA26103786 -> LA26103866, status -4); 3 are another device with the same MABA
         number. So 15 Repoint, 9 Review.
      49 have no replacement anywhere.
      None of the 87 has app work on it.

    What it does, per active row whose Doc is a cancelled call:
      Repoint               the replacement is not a row yet, is the SAME device (SERN), and sits on
                            the row's own order line or on none. The row takes the new Doc, DOC_N
                            and (if it had none) MABA number, and keeps everything attached to it.
      Retire-Imported       the replacement is already a row (with any flags): this row is the
                            duplicate. IsCancelled = 1 (Priority cancelled it) and IsDeleted = 1 (off
                            every screen; all readers filter IsDeleted). Decided by the user,
                            2026-12-06.
      Retire-NoReplacement  no live call carries its MABA number or its device + order document.
                            Same flags.
      Wait-OtherLine        the replacement is in stg.stg_Orders under another order line right now:
                            the merge imports it there, and the next run retires this row.
      Review-OtherLine      the replacement belongs to another order line and is not in staging.
                            Repointing would leave the row on the wrong line, and a later import of
                            the real line would add a second row that nothing retires.
      Review-OtherDevice    the replacement is another device (SERN) with the same MABA number.
      Review-Outbox         would be repointed, but the row has dbo.PriorityStatusOutbox rows, which
                            are keyed by Doc (MBA-911): moving the row would start the new Doc with an
                            empty status history. Not moved here; that data is MBA-911's.
      Review-AppWork        would be retired, but someone worked on the row.
      Review-Ambiguous      two rows resolve to the same replacement and it is not a row yet.
    Wait and Review rows are never written; applied runs list them in
    dbo.ReconcileCancelledServiceCallsLog.ReviewRows.

    App work = calibrators, statuses, IsChecked, IsManuallyAdded, ActualCalibrationDate,
    UpdateUserID and the child tables below. The sync never wrote the others. It reset
    UpdateUserID and ActualCalibrationDate on every in-window row until the stg.MergeOrdersData
    fix of 2026-12-06 (MBA-1073 part 2), after which it never writes either on an existing row.
    So a value present proves work on any row; a 0/NULL proves nothing on a row that was in the
    sync window before that fix.

    The replacement key: MABA number first (what Priority's loader uses, DOCUPD); else the newest
    live call on the same device (SERN) with the same order document (DOC_N). Live MBANUM is unique
    (0 duplicates among live calls since DOC 2400000, 2026-12-06). The replacement's order line is
    resolved like amaba.dbo.vwGetOrders_WorkPlan_Full_new does it (MBA_SERNTRANSCALL -> TRANSORDER
    on DOC_N + PART + KLINE -> ORDI), checked on DOC 2519006 -> ORDI 384480, the line it was
    imported under.

    With @Apply = 1 it also rebuilds dbo.PriorityCancelledServiceCalls, which stg.MergeOrdersData
    uses to keep cancelled calls out of the import, and writes one log row.

    Run with @Apply = 0 first: it reports what would change and touches nothing. Idempotent: after an
    apply, a dry run reports no Repoint and no Retire rows, and the cache has nothing to add or remove.
    Called hourly by stg.MergeOrdersData with @Apply = 1, @Quiet = 1 (no result sets).

    @UseSeededPriority = 1 is for database/tests/Test-ReconcileCancelledServiceCalls.sql only: the
    Priority answers come from the caller's #SeedCancelled (Doc) and #SeedLiveCalls (Doc, SERN,
    DOC_N, MBANUM, ORDI) instead of the linked server. In that mode the cache only gains the seeded
    calls (nothing is deleted, so a test cannot empty the list a running sync reads) and no log row
    is written.

    Each write is one statement and stands on its own, so the procedure opens no transaction and
    leaves XACT_ABORT off: an error must not doom a transaction stg.MergeOrdersData's caller may hold.

    Deploy with Invoke-CalibratorStageSqlFile.ps1 / the prod deploy script, or sqlcmd -f 65001.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

CREATE OR ALTER PROCEDURE dbo.ReconcileCancelledServiceCalls
    @Apply             BIT = 0,
    @Quiet             BIT = 0,
    @UseSeededPriority BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;

    /* The lowest Doc we could care about: active rows, and whatever the import is about to add. */
    DECLARE @MinDoc INT = (SELECT MIN(Doc) FROM dbo.OrderDetailsItems WHERE IsDeleted = 0 AND Doc IS NOT NULL);
    DECLARE @MinStg INT = (SELECT MIN(Doc) FROM stg.stg_Orders WHERE Doc IS NOT NULL);
    IF @MinDoc IS NULL OR @MinStg < @MinDoc SET @MinDoc = @MinStg;

    CREATE TABLE #Cancelled (Doc INT NOT NULL PRIMARY KEY);
    CREATE TABLE #Live
    (
        Doc     INT NOT NULL PRIMARY KEY,
        SERN    INT NULL,
        DOC_N   INT NULL,
        MBANUM  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
        ORDI    INT NULL        /* the replacement's order line; 0/NULL = none; -1 = more than one */
    );
    CREATE TABLE #LiveChunk
    (
        Doc     INT NOT NULL,
        SERN    INT NULL,
        DOC_N   INT NULL,
        MBANUM  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
        MinOrdi INT NULL,
        MaxOrdi INT NULL
    );

    DECLARE @Remote NVARCHAR(MAX), @Oq NVARCHAR(MAX), @Sql NVARCHAR(MAX);

    /* ---- 1. Cancelled calls ------------------------------------------------------------------ */
    IF @UseSeededPriority = 1
        INSERT INTO #Cancelled (Doc) SELECT DISTINCT Doc FROM #SeedCancelled WHERE Doc IS NOT NULL;
    ELSE IF @MinDoc IS NOT NULL
    BEGIN
        SET @Remote = N'SELECT s.DOC FROM amaba.dbo.SERVCALLS s
            JOIN amaba.dbo.CALLSTATUSES cs ON cs.CALLSTATUS = s.CALLSTATUS
            WHERE cs.CANCEL = ''Y'' AND s.DOC >= ' + CAST(@MinDoc AS NVARCHAR(12));
        EXEC dbo.BuildPriorityOpenQuery @RemoteQuery = @Remote, @OpenQuery = @Oq OUTPUT;
        SET @Sql = N'SELECT DISTINCT DOC FROM ' + @Oq;
        INSERT INTO #Cancelled (Doc) EXEC sys.sp_executesql @Sql;

        /* Priority always has cancelled calls in this range (~6,100 on PROD). An empty answer means
           the read went wrong, and must not empty the cache the import filters on. */
        IF NOT EXISTS (SELECT 1 FROM #Cancelled)
            THROW 51080, 'Priority returned no cancelled service calls; dbo.PriorityCancelledServiceCalls left as it was.', 1;
    END

    /* ---- 2. Active rows on a cancelled call -------------------------------------------------- */
    CREATE TABLE #Stale
    (
        /* Keyed like dbo.OrderDetailsItems' own primary key. OrderDetailsItemId alone is an identity
           but NOT unique: STAGE has one id on two rows (112, order lines 54 and 163, 2026-12-06). */
        OrderDetailsItemId   INT NOT NULL,
        OrderDetailId        INT NOT NULL,
        OrderDetailSourceId  INT NULL,      /* Priority ORDI of the row's order line */
        Doc                  INT NOT NULL,
        DOC_N                INT NULL,
        SERN                 INT NULL,
        Mba                  NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
        HasAppWork           BIT NOT NULL,
        HasOutbox            BIT NOT NULL,
        ChunkNo              INT NOT NULL,
        NewDoc               INT NULL,
        NewDocN              INT NULL,
        NewMba               NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
        NewSern              INT NULL,
        NewOrdi              INT NULL,
        MatchedBy            VARCHAR(20) NULL,
        Action               VARCHAR(25) NULL,
        PRIMARY KEY (OrderDetailId, OrderDetailsItemId)
    );

    INSERT INTO #Stale (OrderDetailsItemId, OrderDetailId, OrderDetailSourceId, Doc, DOC_N, SERN, Mba, HasAppWork, HasOutbox, ChunkNo)
    SELECT i.OrderDetailsItemId, i.OrderDetailId, od.OrderDetailSourceId, i.Doc, i.DOC_N, i.SERN,
           NULLIF(LTRIM(RTRIM(i.MbaReportNumber)), N''),
           /* App work = anything a person (or the app on their behalf) attached to the row.
              Not counted: dbo.CalibrationReportFile (ReportArchiveSync, by MABA number - it gives a
              duplicate its own copy) and accessory rows the Priority sync wrote (UpdateUserID = 0;
              all 6,075 on PROD, 2026-12-06). UpdateUserID and ActualCalibrationDate: see the
              header. */
           CASE WHEN ISNULL(i.UpdateUserID, 0) <> 0
                  OR i.MainCalibratorId IS NOT NULL OR i.SecondCalibratorId IS NOT NULL
                  /* MBA-918: AwaitingCalibration with no history row is the hourly
                     dbo.ApplyReceivedDeviceStatus, not a person (a person's has a history row,
                     counted below) */
                  OR (i.CalibrationStatusId IS NOT NULL
                      AND NOT EXISTS (SELECT 1 FROM dbo.Statuses AS st
                                      JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = st.StatusCategoryId
                                      WHERE st.StatusId = i.CalibrationStatusId
                                        AND st.StatusDescriptionENG = 'AwaitingCalibration'
                                        AND sc.StatusDescriptionENG = 'CalibrationStatuses'))
                  OR i.CalibrationReportStatusId IS NOT NULL
                  OR i.ActualCalibrationDate IS NOT NULL
                  OR ISNULL(i.IsChecked, 0) = 1 OR ISNULL(i.IsManuallyAdded, 0) = 1
                  OR EXISTS (SELECT 1 FROM dbo.ClientAccessoryOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId AND ISNULL(x.UpdateUserID, 0) <> 0)
                  OR EXISTS (SELECT 1 FROM dbo.AdditionalEquipmentForOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationCycleMarkers x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationCycleSpecialCalculations x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationCycles x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationEnvironmentalConditions x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationProcessComments x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationRemarks x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationReportSendLog x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.ChannelsToSensorForCalibratoration x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.ConversionParameters x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CustomerPortalRequest x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CustomerPortalRequestItem x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.MeasurmentDeviceToOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToCalibrationCycles x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.OrderItemsStatusesHistory x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.PackingBoxToOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                THEN 1 ELSE 0 END,
           CASE WHEN EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                THEN 1 ELSE 0 END,
           (ROW_NUMBER() OVER (ORDER BY i.OrderDetailsItemId, i.OrderDetailId) - 1) / 100
    FROM dbo.OrderDetailsItems AS i
    INNER JOIN #Cancelled AS c ON c.Doc = i.Doc
    INNER JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
    WHERE i.IsDeleted = 0;

    /* ---- 3. Live replacement candidates, 100 rows per Priority call --------------------------
       OPENQUERY's query text is capped at 8 KB; 100 rows' keys stay far below it. Only digits and
       '/' are spliced as a MABA number, so nothing from a row can break out of its quotes. */
    DECLARE @Chunk INT = 0, @MaxChunk INT = (SELECT MAX(ChunkNo) FROM #Stale);
    DECLARE @MbaList NVARCHAR(MAX), @SernList NVARCHAR(MAX), @DocNList NVARCHAR(MAX), @Where NVARCHAR(MAX);

    IF @UseSeededPriority = 1
        INSERT INTO #Live (Doc, SERN, DOC_N, MBANUM, ORDI)
        SELECT Doc, MAX(SERN), MAX(DOC_N), MAX(MBANUM), MAX(ORDI) FROM #SeedLiveCalls GROUP BY Doc;
    ELSE
    WHILE @Chunk <= @MaxChunk
    BEGIN
        SELECT @MbaList = STRING_AGG(CAST(N'''' + Mba + N'''' AS NVARCHAR(MAX)), N',')
        FROM (SELECT DISTINCT Mba FROM #Stale WHERE ChunkNo = @Chunk AND Mba NOT LIKE N'%[^0-9/]%') AS x;

        SELECT @SernList = STRING_AGG(CAST(SERN AS NVARCHAR(MAX)), N',')
        FROM (SELECT DISTINCT SERN FROM #Stale WHERE ChunkNo = @Chunk AND SERN IS NOT NULL AND DOC_N IS NOT NULL) AS x;

        SELECT @DocNList = STRING_AGG(CAST(DOC_N AS NVARCHAR(MAX)), N',')
        FROM (SELECT DISTINCT DOC_N FROM #Stale WHERE ChunkNo = @Chunk AND SERN IS NOT NULL AND DOC_N IS NOT NULL) AS x;

        SET @Where = CONCAT_WS(N' OR ',
            CASE WHEN @MbaList  IS NOT NULL THEN N'm.MBANUM IN (' + @MbaList + N')' END,
            CASE WHEN @SernList IS NOT NULL THEN N'(s.SERN IN (' + @SernList + N') AND m.DOC_N IN (' + @DocNList + N'))' END);

        IF @Where <> N''
        BEGIN
            /* The order line, joined as the import view does; LEFT so a call with no line still
               comes back (ORDI NULL), and grouped so a call on two lines is visible (Min <> Max). */
            SET @Remote = N'SELECT s.DOC, s.SERN, m.DOC_N, m.MBANUM, MIN(tro.ORDI) AS MinOrdi, MAX(tro.ORDI) AS MaxOrdi
                FROM amaba.dbo.SERVCALLS s
                JOIN amaba.dbo.CALLSTATUSES cs ON cs.CALLSTATUS = s.CALLSTATUS
                JOIN amaba.dbo.MBA_DOCUMENTS m ON m.DOC = s.DOC
                LEFT JOIN amaba.dbo.MBA_SERNTRANSCALL mc ON mc.CALL = s.DOC AND mc.TYPE = ''N''
                LEFT JOIN amaba.dbo.TRANSORDER tro ON tro.DOC = m.DOC_N AND tro.PART = s.PART AND tro.KLINE = mc.KLINE
                WHERE ISNULL(cs.CANCEL, '''') <> ''Y'' AND s.DOC >= ' + CAST(@MinDoc AS NVARCHAR(12)) + N'
                  AND (' + @Where + N')
                GROUP BY s.DOC, s.SERN, m.DOC_N, m.MBANUM';
            EXEC dbo.BuildPriorityOpenQuery @RemoteQuery = @Remote, @OpenQuery = @Oq OUTPUT;
            SET @Sql = N'SELECT DOC, SERN, DOC_N, MBANUM, MinOrdi, MaxOrdi FROM ' + @Oq;

            TRUNCATE TABLE #LiveChunk;
            INSERT INTO #LiveChunk (Doc, SERN, DOC_N, MBANUM, MinOrdi, MaxOrdi) EXEC sys.sp_executesql @Sql;

            INSERT INTO #Live (Doc, SERN, DOC_N, MBANUM, ORDI)
            SELECT Doc, MAX(SERN), MAX(DOC_N), MAX(LTRIM(RTRIM(MBANUM))),
                   CASE WHEN MIN(MinOrdi) = MAX(MaxOrdi) THEN MIN(MinOrdi)
                        WHEN MIN(MinOrdi) IS NULL THEN NULL
                        ELSE -1 END
            FROM #LiveChunk AS lc
            WHERE NOT EXISTS (SELECT 1 FROM #Live AS l WHERE l.Doc = lc.Doc)
            GROUP BY Doc;
        END

        SET @Chunk += 1;
    END

    /* ---- 4. Resolve the replacement: MABA number first, then device + order document ----------- */
    ;WITH ByMba AS
    (
        SELECT st.OrderDetailId, st.OrderDetailsItemId, l.Doc, l.DOC_N, l.MBANUM, l.SERN, l.ORDI,
               ROW_NUMBER() OVER (PARTITION BY st.OrderDetailId, st.OrderDetailsItemId ORDER BY l.Doc DESC) AS rn
        FROM #Stale AS st
        INNER JOIN #Live AS l ON l.MBANUM = st.Mba AND l.Doc <> st.Doc
    )
    UPDATE st
    SET NewDoc = b.Doc, NewDocN = b.DOC_N, NewMba = NULLIF(b.MBANUM, N''), NewSern = b.SERN, NewOrdi = b.ORDI,
        MatchedBy = 'MABA number'
    FROM #Stale AS st
    INNER JOIN ByMba AS b ON b.OrderDetailId = st.OrderDetailId AND b.OrderDetailsItemId = st.OrderDetailsItemId AND b.rn = 1;

    ;WITH BySern AS
    (
        SELECT st.OrderDetailId, st.OrderDetailsItemId, l.Doc, l.DOC_N, l.MBANUM, l.SERN, l.ORDI,
               ROW_NUMBER() OVER (PARTITION BY st.OrderDetailId, st.OrderDetailsItemId ORDER BY l.Doc DESC) AS rn
        FROM #Stale AS st
        INNER JOIN #Live AS l ON l.SERN = st.SERN AND l.DOC_N = st.DOC_N AND l.Doc <> st.Doc
        WHERE st.NewDoc IS NULL
    )
    UPDATE st
    SET NewDoc = b.Doc, NewDocN = b.DOC_N, NewMba = NULLIF(b.MBANUM, N''), NewSern = b.SERN, NewOrdi = b.ORDI,
        MatchedBy = 'device + order doc'
    FROM #Stale AS st
    INNER JOIN BySern AS b ON b.OrderDetailId = st.OrderDetailId AND b.OrderDetailsItemId = st.OrderDetailsItemId AND b.rn = 1;

    /* ---- 5. Decide ------------------------------------------------------------------------------ */
    UPDATE st
    SET Action = CASE
        WHEN st.NewDoc IS NULL
            THEN IIF(st.HasAppWork = 1, 'Review-AppWork', 'Retire-NoReplacement')
        WHEN EXISTS (SELECT 1 FROM dbo.OrderDetailsItems AS j WHERE j.Doc = st.NewDoc)
            THEN IIF(st.HasAppWork = 1, 'Review-AppWork', 'Retire-Imported')
        WHEN (SELECT COUNT(*) FROM #Stale AS s2 WHERE s2.NewDoc = st.NewDoc) > 1
            THEN 'Review-Ambiguous'
        /* Spelled out: NOT (a = b) is UNKNOWN, not TRUE, when either side is NULL. A row with no
           SERN can only get here through the MABA-number match, and must not be repointed blind. */
        WHEN st.SERN IS NULL OR st.NewSern IS NULL OR st.SERN <> st.NewSern
            THEN 'Review-OtherDevice'
        WHEN EXISTS (SELECT 1 FROM stg.stg_Orders AS o
                     WHERE o.Doc = st.NewDoc AND o.OrderDetailId <> ISNULL(st.OrderDetailSourceId, -1))
            THEN 'Wait-OtherLine'
        WHEN ISNULL(st.NewOrdi, 0) <> 0 AND st.NewOrdi <> ISNULL(st.OrderDetailSourceId, -1)
            THEN 'Review-OtherLine'
        WHEN st.HasOutbox = 1
            THEN 'Review-Outbox'
        ELSE 'Repoint' END
    FROM #Stale AS st;

    DECLARE @CacheAdd INT =
        (SELECT COUNT(*) FROM #Cancelled AS x WHERE NOT EXISTS (SELECT 1 FROM dbo.PriorityCancelledServiceCalls AS c WHERE c.Doc = x.Doc));
    DECLARE @CacheRemove INT = CASE WHEN @MinDoc IS NULL OR @UseSeededPriority = 1 THEN 0 ELSE
        (SELECT COUNT(*) FROM dbo.PriorityCancelledServiceCalls AS c WHERE NOT EXISTS (SELECT 1 FROM #Cancelled AS x WHERE x.Doc = c.Doc)) END;

    /* ---- 6. Write ------------------------------------------------------------------------------- */
    DECLARE @Repointed INT = 0, @Retired INT = 0, @CacheAdded INT = 0, @CacheRemoved INT = 0;

    IF @Apply = 1
    BEGIN
        /* i.Doc = st.Doc AND IsDeleted = 0: only rows still as they were read. */
        UPDATE i
        SET Doc             = st.NewDoc,
            DOC_N           = COALESCE(st.NewDocN, i.DOC_N),
            MbaReportNumber = COALESCE(st.Mba, st.NewMba, i.MbaReportNumber),
            UpdatedDate     = SYSUTCDATETIME()
        FROM dbo.OrderDetailsItems AS i
        INNER JOIN #Stale AS st ON st.OrderDetailId = i.OrderDetailId AND st.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE st.Action = 'Repoint' AND i.Doc = st.Doc AND i.IsDeleted = 0;
        SET @Repointed = @@ROWCOUNT;

        UPDATE i
        SET IsCancelled = 1,
            IsDeleted   = 1,
            UpdatedDate = SYSUTCDATETIME()
        FROM dbo.OrderDetailsItems AS i
        INNER JOIN #Stale AS st ON st.OrderDetailId = i.OrderDetailId AND st.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE st.Action IN ('Retire-Imported', 'Retire-NoReplacement') AND i.Doc = st.Doc AND i.IsDeleted = 0;
        SET @Retired = @@ROWCOUNT;

        /* Rebuild the cache only from a real answer (step 1 threw on an empty one). A seeded test
           run only adds its calls: deleting would empty the list a running sync filters on. */
        IF @MinDoc IS NOT NULL AND @UseSeededPriority = 0
        BEGIN
            DELETE c FROM dbo.PriorityCancelledServiceCalls AS c
            WHERE NOT EXISTS (SELECT 1 FROM #Cancelled AS x WHERE x.Doc = c.Doc);
            SET @CacheRemoved = @@ROWCOUNT;
        END

        INSERT INTO dbo.PriorityCancelledServiceCalls (Doc)
        SELECT x.Doc FROM #Cancelled AS x
        WHERE NOT EXISTS (SELECT 1 FROM dbo.PriorityCancelledServiceCalls AS c WHERE c.Doc = x.Doc);
        SET @CacheAdded = @@ROWCOUNT;

        IF @UseSeededPriority = 0
        BEGIN
            INSERT INTO dbo.ReconcileCancelledServiceCallsLog
                (CancelledInPriority, ActiveRowsOnCancelledCall, Repointed, Retired, Waiting, Review,
                 CacheAdded, CacheRemoved, ReviewRows)
            SELECT (SELECT COUNT(*) FROM #Cancelled), (SELECT COUNT(*) FROM #Stale), @Repointed, @Retired,
                   (SELECT COUNT(*) FROM #Stale WHERE Action LIKE 'Wait-%'),
                   (SELECT COUNT(*) FROM #Stale WHERE Action LIKE 'Review-%'),
                   @CacheAdded, @CacheRemoved,
                   LEFT((SELECT STRING_AGG(CAST(CONCAT(Action, ':', OrderDetailId, '/', OrderDetailsItemId, ':', Doc) AS NVARCHAR(MAX)), N', ')
                         WITHIN GROUP (ORDER BY Action, OrderDetailsItemId)
                         FROM #Stale WHERE Action LIKE 'Wait-%' OR Action LIKE 'Review-%'), 4000);

            DELETE FROM dbo.ReconcileCancelledServiceCallsLog WHERE RanAt < DATEADD(DAY, -90, SYSUTCDATETIME());
        END
    END

    IF @Quiet = 1 RETURN;

    /* ---- 7. Report ------------------------------------------------------------------------------ */
    SELECT @Apply                                                                AS Applied,
           @MinDoc                                                               AS FromDoc,
           (SELECT COUNT(*) FROM #Cancelled)                                     AS CancelledInPriority,
           (SELECT COUNT(*) FROM #Stale)                                         AS ActiveRowsOnCancelledCall,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Repoint')                AS Repoint,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Retire-Imported')        AS RetireImported,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Retire-NoReplacement')   AS RetireNoReplacement,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Wait-OtherLine')         AS WaitOtherLine,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-OtherLine')       AS ReviewOtherLine,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-OtherDevice')     AS ReviewOtherDevice,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-Outbox')          AS ReviewOutbox,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-AppWork')         AS ReviewAppWork,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-Ambiguous')       AS ReviewAmbiguous,
           @CacheAdd                                                             AS CacheToAdd,
           @CacheRemove                                                          AS CacheToRemove,
           @Repointed                                                            AS RowsRepointed,
           @Retired                                                              AS RowsRetired,
           @CacheAdded                                                           AS CacheAdded,
           @CacheRemoved                                                         AS CacheRemoved;

    SELECT st.Action, st.MatchedBy, wp.OrderNumber, st.OrderDetailId, st.OrderDetailsItemId, st.Doc AS CancelledDoc,
           st.NewDoc, st.Mba AS MabaNo, st.NewMba AS NewMabaNo, st.SERN, st.NewSern,
           st.OrderDetailSourceId AS Ordi, st.NewOrdi, st.DOC_N, st.NewDocN, st.HasAppWork, st.HasOutbox,
           (SELECT TOP (1) j.OrderDetailsItemId FROM dbo.OrderDetailsItems AS j
            WHERE j.Doc = st.NewDoc AND NOT (j.OrderDetailId = st.OrderDetailId AND j.OrderDetailsItemId = st.OrderDetailsItemId)
            ORDER BY j.IsDeleted, j.OrderDetailsItemId) AS ReplacementItemId
    FROM #Stale AS st
    INNER JOIN dbo.OrderDetails AS od ON od.OrderDetailId = st.OrderDetailId
    INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    ORDER BY st.Action, st.OrderDetailsItemId, st.OrderDetailId;
END
GO
