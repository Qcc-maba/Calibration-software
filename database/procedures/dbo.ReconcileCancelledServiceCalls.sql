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
      38 have a live replacement:  20 by MABA number, 18 more by device + order document
                                   (rows that never had a MABA number). Where both keys exist they
                                   agree (16 of 16).
         14 of those replacements were already imported as a second row (the device was listed
         twice); 24 were not.
      49 have no replacement anywhere.
      None of the 87 has app work on it (no user update, calibrator, status or child rows other
      than the sync-written report-file and accessory rows).

    What it does, per active row whose Doc is a cancelled call:
      Repoint               a live replacement exists and is not a row yet: the row takes the new
                            Doc, DOC_N and (if it had none) MABA number. Keeps everything attached to
                            the row.
      Retire-Imported       the replacement is already a row (with any flags): this row is the
                            duplicate. IsCancelled = 1 (Priority cancelled it) and IsDeleted = 1 (off
                            every screen; all readers filter IsDeleted). Decided by the user,
                            2026-12-06.
      Retire-NoReplacement  no live call carries its MABA number or its device + order document.
                            Same flags.
      Wait-OtherLine        the replacement is in stg.stg_Orders under a different order line. Left
                            alone: the merge imports it there, and the next run retires this row.
                            Repointing would need to move the row to another line (part of the
                            primary key).
      Review-AppWork        would be retired, but someone worked on the row. Reported, never
                            written: retiring would hide that work.
      Review-Ambiguous      two rows resolve to the same replacement and it is not a row yet.
                            Reported, never written.
    The replacement key: MABA number first (what Priority's loader uses, DOCUPD); else the newest
    live call on the same device (SERN) with the same order document (DOC_N). Live MBANUM is unique
    (0 duplicates among live calls since DOC 2400000, 2026-12-06).

    With @Apply = 1 it also rebuilds dbo.PriorityCancelledServiceCalls, which stg.MergeOrdersData
    uses to keep cancelled calls out of the import.

    Run with @Apply = 0 first: it reports what would change and touches nothing. Idempotent: after an
    apply, a dry run reports no Repoint and no Retire rows, and the cache has nothing to add or remove.
    Called hourly by stg.MergeOrdersData with @Apply = 1, @Quiet = 1 (no result sets).

    @UseSeededPriority = 1 is for database/tests/Test-ReconcileCancelledServiceCalls.sql only: the
    Priority answers come from the caller's #SeedCancelled (Doc) and #SeedLiveCalls (Doc, SERN,
    DOC_N, MBANUM) instead of the linked server.

    Each write is one statement and stands on its own, so the procedure opens no transaction and
    leaves XACT_ABORT off: an error must not doom a transaction stg.MergeOrdersData's caller may hold.
*/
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
        MBANUM  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL
    );
    CREATE TABLE #LiveChunk
    (
        Doc     INT NOT NULL,
        SERN    INT NULL,
        DOC_N   INT NULL,
        MBANUM  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL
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
        ChunkNo              INT NOT NULL,
        NewDoc               INT NULL,
        NewDocN              INT NULL,
        NewMba               NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
        MatchedBy            VARCHAR(20) NULL,
        Action               VARCHAR(25) NULL,
        PRIMARY KEY (OrderDetailId, OrderDetailsItemId)
    );

    INSERT INTO #Stale (OrderDetailsItemId, OrderDetailId, OrderDetailSourceId, Doc, DOC_N, SERN, Mba, HasAppWork, ChunkNo)
    SELECT i.OrderDetailsItemId, i.OrderDetailId, od.OrderDetailSourceId, i.Doc, i.DOC_N, i.SERN,
           NULLIF(LTRIM(RTRIM(i.MbaReportNumber)), N''),
           /* App work = anything a person (or the app on their behalf) attached to the row.
              Not counted: dbo.CalibrationReportFile (ReportArchiveSync, by MABA number - it gives a
              duplicate its own copy) and accessory rows the Priority sync wrote (UpdateUserID = 0;
              all 6,075 on PROD, 2026-12-06). */
           CASE WHEN ISNULL(i.UpdateUserID, 0) <> 0
                  OR i.MainCalibratorId IS NOT NULL OR i.SecondCalibratorId IS NOT NULL
                  OR i.CalibrationStatusId IS NOT NULL OR i.CalibrationReportStatusId IS NOT NULL
                  OR i.ActualCalibrationDate IS NOT NULL
                  OR ISNULL(i.IsChecked, 0) = 1 OR ISNULL(i.IsManuallyAdded, 0) = 1
                  OR EXISTS (SELECT 1 FROM dbo.ClientAccessoryOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId AND ISNULL(x.UpdateUserID, 0) <> 0)
                  OR EXISTS (SELECT 1 FROM dbo.AdditionalEquipmentForOrderDetailsItems x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
                  OR EXISTS (SELECT 1 FROM dbo.CalibrationCycleMarkers x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId)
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
        INSERT INTO #Live (Doc, SERN, DOC_N, MBANUM)
        SELECT Doc, MAX(SERN), MAX(DOC_N), MAX(MBANUM) FROM #SeedLiveCalls GROUP BY Doc;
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
            SET @Remote = N'SELECT s.DOC, s.SERN, m.DOC_N, m.MBANUM FROM amaba.dbo.SERVCALLS s
                JOIN amaba.dbo.CALLSTATUSES cs ON cs.CALLSTATUS = s.CALLSTATUS
                JOIN amaba.dbo.MBA_DOCUMENTS m ON m.DOC = s.DOC
                WHERE ISNULL(cs.CANCEL, '''') <> ''Y'' AND s.DOC >= ' + CAST(@MinDoc AS NVARCHAR(12)) + N'
                  AND (' + @Where + N')';
            EXEC dbo.BuildPriorityOpenQuery @RemoteQuery = @Remote, @OpenQuery = @Oq OUTPUT;
            SET @Sql = N'SELECT DOC, SERN, DOC_N, MBANUM FROM ' + @Oq;

            TRUNCATE TABLE #LiveChunk;
            INSERT INTO #LiveChunk (Doc, SERN, DOC_N, MBANUM) EXEC sys.sp_executesql @Sql;

            INSERT INTO #Live (Doc, SERN, DOC_N, MBANUM)
            SELECT Doc, MAX(SERN), MAX(DOC_N), MAX(LTRIM(RTRIM(MBANUM)))
            FROM #LiveChunk AS lc
            WHERE NOT EXISTS (SELECT 1 FROM #Live AS l WHERE l.Doc = lc.Doc)
            GROUP BY Doc;
        END

        SET @Chunk += 1;
    END

    /* ---- 4. Resolve the replacement: MABA number first, then device + order document ----------- */
    ;WITH ByMba AS
    (
        SELECT st.OrderDetailId, st.OrderDetailsItemId, l.Doc, l.DOC_N, l.MBANUM,
               ROW_NUMBER() OVER (PARTITION BY st.OrderDetailId, st.OrderDetailsItemId ORDER BY l.Doc DESC) AS rn
        FROM #Stale AS st
        INNER JOIN #Live AS l ON l.MBANUM = st.Mba AND l.Doc <> st.Doc
    )
    UPDATE st
    SET NewDoc = b.Doc, NewDocN = b.DOC_N, NewMba = NULLIF(b.MBANUM, N''), MatchedBy = 'MABA number'
    FROM #Stale AS st
    INNER JOIN ByMba AS b ON b.OrderDetailId = st.OrderDetailId AND b.OrderDetailsItemId = st.OrderDetailsItemId AND b.rn = 1;

    ;WITH BySern AS
    (
        SELECT st.OrderDetailId, st.OrderDetailsItemId, l.Doc, l.DOC_N, l.MBANUM,
               ROW_NUMBER() OVER (PARTITION BY st.OrderDetailId, st.OrderDetailsItemId ORDER BY l.Doc DESC) AS rn
        FROM #Stale AS st
        INNER JOIN #Live AS l ON l.SERN = st.SERN AND l.DOC_N = st.DOC_N AND l.Doc <> st.Doc
        WHERE st.NewDoc IS NULL
    )
    UPDATE st
    SET NewDoc = b.Doc, NewDocN = b.DOC_N, NewMba = NULLIF(b.MBANUM, N''), MatchedBy = 'device + order doc'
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
        WHEN EXISTS (SELECT 1 FROM stg.stg_Orders AS o
                     WHERE o.Doc = st.NewDoc AND o.OrderDetailId <> ISNULL(st.OrderDetailSourceId, -1))
            THEN 'Wait-OtherLine'
        ELSE 'Repoint' END
    FROM #Stale AS st;

    DECLARE @CacheAdd INT =
        (SELECT COUNT(*) FROM #Cancelled AS x WHERE NOT EXISTS (SELECT 1 FROM dbo.PriorityCancelledServiceCalls AS c WHERE c.Doc = x.Doc));
    DECLARE @CacheRemove INT = CASE WHEN @MinDoc IS NULL AND @UseSeededPriority = 0 THEN 0 ELSE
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
            UpdatedDate     = GETDATE()
        FROM dbo.OrderDetailsItems AS i
        INNER JOIN #Stale AS st ON st.OrderDetailId = i.OrderDetailId AND st.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE st.Action = 'Repoint' AND i.Doc = st.Doc AND i.IsDeleted = 0;
        SET @Repointed = @@ROWCOUNT;

        UPDATE i
        SET IsCancelled = 1,
            IsDeleted   = 1,
            UpdatedDate = GETDATE()
        FROM dbo.OrderDetailsItems AS i
        INNER JOIN #Stale AS st ON st.OrderDetailId = i.OrderDetailId AND st.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE st.Action IN ('Retire-Imported', 'Retire-NoReplacement') AND i.Doc = st.Doc AND i.IsDeleted = 0;
        SET @Retired = @@ROWCOUNT;

        /* Rebuild the cache only from a real answer (step 1 threw on an empty one). */
        IF @MinDoc IS NOT NULL OR @UseSeededPriority = 1
        BEGIN
            DELETE c FROM dbo.PriorityCancelledServiceCalls AS c
            WHERE NOT EXISTS (SELECT 1 FROM #Cancelled AS x WHERE x.Doc = c.Doc);
            SET @CacheRemoved = @@ROWCOUNT;

            INSERT INTO dbo.PriorityCancelledServiceCalls (Doc)
            SELECT x.Doc FROM #Cancelled AS x
            WHERE NOT EXISTS (SELECT 1 FROM dbo.PriorityCancelledServiceCalls AS c WHERE c.Doc = x.Doc);
            SET @CacheAdded = @@ROWCOUNT;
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
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-AppWork')         AS ReviewAppWork,
           (SELECT COUNT(*) FROM #Stale WHERE Action = 'Review-Ambiguous')       AS ReviewAmbiguous,
           @CacheAdd                                                             AS CacheToAdd,
           @CacheRemove                                                          AS CacheToRemove,
           @Repointed                                                            AS RowsRepointed,
           @Retired                                                              AS RowsRetired,
           @CacheAdded                                                           AS CacheAdded,
           @CacheRemoved                                                         AS CacheRemoved;

    SELECT st.Action, st.MatchedBy, wp.OrderNumber, st.OrderDetailsItemId, st.Doc AS CancelledDoc,
           st.NewDoc, st.Mba AS MabaNo, st.NewMba AS NewMabaNo, st.SERN, st.DOC_N, st.NewDocN, st.HasAppWork,
           (SELECT TOP (1) j.OrderDetailsItemId FROM dbo.OrderDetailsItems AS j
            WHERE j.Doc = st.NewDoc AND NOT (j.OrderDetailId = st.OrderDetailId AND j.OrderDetailsItemId = st.OrderDetailsItemId)
            ORDER BY j.IsDeleted, j.OrderDetailsItemId) AS ReplacementItemId
    FROM #Stale AS st
    INNER JOIN dbo.OrderDetails AS od ON od.OrderDetailId = st.OrderDetailId
    INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    ORDER BY st.Action, st.OrderDetailsItemId, st.OrderDetailId;
END
GO
