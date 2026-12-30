/*
    dbo.ApplyReceivedDeviceStatus                                                      MBA-918
    ---------------------------------------------------------------------------------------------
    A device received at MABA is "awaiting calibration" (ממתין לכיול). Agreed by Eyal and Idan on
    2026-12-29 (MBA-918 comments 39423, 39428): the receipt happens in Priority, when the device
    is scanned in, and nobody records anything in the app for it.

    WHICH SIGNAL MEANS "RECEIVED"
    -----------------------------
    The device row itself. Measured on the local copy of STAGE on 2026-12-29 (MBA-918 39443):
      * the hourly stg.MergeOrdersData brings a device row only together with its receiving
        document: all 4,622 rows with a Doc have a DOC_N, and none was created before the
        receipt date (CustomerReceivingDate);
      * Priority's AA "Received" step is NOT the receipt: on 94% of devices it is written 1-7 days
        after the receiving document, when MABA 2000 opens the calibration.
    So a row with a DOC_N is a received device, and it is known within the hour.

    MABA 2000 STILL DOES THE CALIBRATIONS (until February 2027)
    -----------------------------------------------------------
    Nothing carries MABA 2000's progress into CalibrationStatusId: on PROD, 6,935 of 6,949 lines
    created in the six months to 2026-12-28 that the app did not open have no status at all. A device
    set to "awaiting calibration" here and then calibrated in MABA 2000 would stay "awaiting" forever,
    including in the customer portal. So:
      1. RECEIVE: a received device with no status gets AwaitingCalibration, unless MABA 2000 has
         already taken it - its Priority log has a step after AA (AC, GR, H2, TX ...) that the app
         did not send (no AC of its own in dbo.PriorityStatusOutbox).
      2. RELEASE: a device that step 1 set to AwaitingCalibration and that MABA 2000 has since
         taken goes back to no status, which is what it would have had without this procedure.
         Only step 1's: an AwaitingCalibration a person set has a history row and is kept. Its progress and result
         are then read from Priority (dbo.fnCalibrationConclusion, dbo.vwOrderDetailsItemsPriorityStatus).
      3. NOT THE APP'S OWN DOCS, NOR OLD ONES (STAGE pre-flight, 2026-12-30): step 1 also skips a Doc the app
         has sent anything to Priority for (any row in dbo.PriorityStatusOutbox, whatever its state) - the app
         already worked on that device, so "awaiting" would move it backward (on STAGE: a Doc the app took
         through PI and UG, and one whose AC was Loaded before Priority's log showed it) - and a device received
         more than @MaxAgeDays ago (default 90): a receipt months old with only AA in the log is a leftover,
         not a device waiting at the bench (STAGE: 7 such Docs from May to August 2026).
    It never touches any other status, so it can never move a device backward from a step the app
    or a person set. A device calibrated in the app gets its AC into the outbox when the calibration
    opens, so step 2 never applies to it.

    The pickup from the customer ("נאסף") is not set here: at pickup the device row does not exist
    yet. That is MBA-1139.

    No history row (dbo.OrderItemsStatusesHistory) and no UpdateUserID: this is the system, not a
    person, and dbo.ReconcileCancelledServiceCalls counts either one as "someone worked on this
    row". It ignores AwaitingCalibration for the same reason (MBA-918).

        @Apply = 0 : dry run (default). Counts what would change and lists a sample. Writes nothing.
        @Apply = 1 : writes.
        @MaxAgeDays : how far back a receipt counts (default 90 days).

    Idempotent: a second run reports zero. Run hourly after dbo.RefreshPriorityCalibrationStatus,
    which calls it (the AC/GR steps that decide step 2 arrive there).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

CREATE OR ALTER PROCEDURE dbo.ApplyReceivedDeviceStatus
    @Apply BIT = 0,
    @MaxAgeDays INT = 90
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* By name: status ids differ between STAGE and PROD. */
    DECLARE @AwaitingId INT =
        (SELECT s.StatusId
         FROM dbo.Statuses AS s
         JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = s.StatusCategoryId
         WHERE s.StatusDescriptionENG = 'AwaitingCalibration'
           AND sc.StatusDescriptionENG = 'CalibrationStatuses');

    IF @AwaitingId IS NULL
        THROW 51000, 'Status AwaitingCalibration (CalibrationStatuses) does not exist.', 1;

    /* Docs MABA 2000 has taken: a Priority step after the receipt that the app did not send. An AC of
       the app's counts only in a state that goes to Priority - the list dbo.fnCalibrationConclusion uses.
       ReportOnly is never sent, so under it every later Priority step is MABA 2000's (review of #179). */
    CREATE TABLE #TakenByMaba2000 (Doc INT NOT NULL PRIMARY KEY);

    INSERT INTO #TakenByMaba2000 (Doc)
    SELECT DISTINCT g.Doc
    FROM dbo.PriorityCalibrationStatusLog AS g
    WHERE g.StatusCode <> 'AA'
      AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS o
                      WHERE o.Doc = g.Doc AND o.StatusCode = 'AC'
                        AND o.State IN ('Pending', 'Sent', 'Loaded', 'Rejected'));

    CREATE TABLE #Change
    (
        OrderDetailId      INT NOT NULL,
        OrderDetailsItemId INT NOT NULL,
        Doc                INT NULL,
        Action_            VARCHAR(8) NOT NULL,   /* receive / release */
        PRIMARY KEY (OrderDetailId, OrderDetailsItemId)
    );

    INSERT INTO #Change (OrderDetailId, OrderDetailsItemId, Doc, Action_)
    SELECT i.OrderDetailId, i.OrderDetailsItemId, i.Doc, 'receive'
    FROM dbo.OrderDetailsItems AS i
    WHERE i.IsDeleted = 0
      AND i.CalibrationStatusId IS NULL
      AND ISNULL(i.DOC_N, 0) <> 0
      AND NOT EXISTS (SELECT 1 FROM #TakenByMaba2000 AS t WHERE t.Doc = i.Doc)
      /* the app's own Docs: the app already worked on the device */
      AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS o WHERE o.Doc = i.Doc)
      /* nor a receipt months old: a leftover, not a device at the bench */
      AND COALESCE(i.CustomerReceivingDate, i.CreatedDate) >= DATEADD(DAY, -@MaxAgeDays, CAST(SYSUTCDATETIME() AS DATE));

    INSERT INTO #Change (OrderDetailId, OrderDetailsItemId, Doc, Action_)
    SELECT i.OrderDetailId, i.OrderDetailsItemId, i.Doc, 'release'
    FROM dbo.OrderDetailsItems AS i
    JOIN #TakenByMaba2000 AS t ON t.Doc = i.Doc
    WHERE i.IsDeleted = 0
      AND i.CalibrationStatusId = @AwaitingId
      /* only what step 1 set: a person's AwaitingCalibration has a history row */
      AND NOT EXISTS (SELECT 1 FROM dbo.OrderItemsStatusesHistory AS h
                      WHERE h.OrderDetailsItemId = i.OrderDetailsItemId AND h.StatusId = @AwaitingId);

    SELECT Applied   = @Apply,
           ToReceive = (SELECT COUNT(*) FROM #Change WHERE Action_ = 'receive'),
           ToRelease = (SELECT COUNT(*) FROM #Change WHERE Action_ = 'release');

    IF @Apply = 0
    BEGIN
        SELECT TOP (20) c.Action_, c.OrderDetailId, c.OrderDetailsItemId, c.Doc,
               i.DOC_N, i.CustomerReceivingDate, i.CreatedDate
        FROM #Change AS c
        JOIN dbo.OrderDetailsItems AS i
          ON i.OrderDetailId = c.OrderDetailId AND i.OrderDetailsItemId = c.OrderDetailsItemId
        ORDER BY c.Action_, c.OrderDetailsItemId DESC;
        RETURN;
    END

    BEGIN TRY
        BEGIN TRAN;

        /* The conditions are repeated in the UPDATEs, so a status the app wrote between the read
           above and this write is never overwritten. */
        UPDATE i
        SET i.CalibrationStatusId = @AwaitingId,
            i.UpdatedDate         = SYSUTCDATETIME()
        FROM dbo.OrderDetailsItems AS i
        JOIN #Change AS c
          ON c.OrderDetailId = i.OrderDetailId AND c.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE c.Action_ = 'receive'
          AND i.CalibrationStatusId IS NULL;

        UPDATE i
        SET i.CalibrationStatusId = NULL,
            i.UpdatedDate         = SYSUTCDATETIME()
        FROM dbo.OrderDetailsItems AS i
        JOIN #Change AS c
          ON c.OrderDetailId = i.OrderDetailId AND c.OrderDetailsItemId = i.OrderDetailsItemId
        WHERE c.Action_ = 'release'
          AND i.CalibrationStatusId = @AwaitingId
          /* review of #179: a person who chose AwaitingCalibration since the read keeps it */
          AND NOT EXISTS (SELECT 1 FROM dbo.OrderItemsStatusesHistory AS h
                          WHERE h.OrderDetailsItemId = i.OrderDetailsItemId AND h.StatusId = @AwaitingId);

        COMMIT;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        THROW;
    END CATCH
END
GO

/*
    Running it
    ----------
    Hourly, at the end of dbo.RefreshPriorityCalibrationStatus @Apply = 1. By hand:
        EXEC dbo.ApplyReceivedDeviceStatus;              -- dry run: read the counts
        EXEC dbo.ApplyReceivedDeviceStatus @Apply = 1;
        EXEC dbo.ApplyReceivedDeviceStatus;              -- must now report 0 / 0
*/
