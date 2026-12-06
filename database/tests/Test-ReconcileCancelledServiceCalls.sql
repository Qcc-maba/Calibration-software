/*
    Test-ReconcileCancelledServiceCalls                                                MBA-1073
    ---------------------------------------------------------------------------------------------
    dbo.ReconcileCancelledServiceCalls moves device rows off cancelled Priority service calls.
    Runs it with @UseSeededPriority = 1, so the Priority answers are the ones seeded below and the
    linked server is not read. Writes inside a transaction and rolls everything back. Returns one
    row per check: PASS / FAIL and what was seen.

      1. Repoint by MABA number, replacement on no order line: the row takes its Doc and DOC_N.
      2. Repoint by device + order document, replacement on the row's own order line: the row takes
         its Doc and its MABA number.
      3. Retire-Imported: the replacement is already a row -> IsCancelled = 1, IsDeleted = 1.
      4. Retire-NoReplacement: no live call -> IsCancelled = 1, IsDeleted = 1.
      5. Review-AppWork: same as 4 but someone worked on the row -> left untouched.
      6. The replacement row of check 3 is left untouched.
      7. The cancelled-call list gained the seeded calls and kept every real row (a seeded run never
         deletes, so a test cannot empty the list a running sync reads).
      8. A dry run (@Apply = 0) after the apply writes nothing; only the Review rows are still active
         on a cancelled call.
      9. A row sharing row A's OrderDetailsItemId on another order line is untouched: the id alone is
         not unique (STAGE has one such pair); the procedure keys on (OrderDetailId, OrderDetailsItemId).
     10. Review-OtherDevice: same MABA number, another device (SERN) -> untouched.
     11. Review-OtherLine: same device, the replacement on another order line -> untouched.
     12. Review-Outbox: would be repointed, but the row has a dbo.PriorityStatusOutbox row (keyed by
         Doc, MBA-911) -> untouched.
     13. Review-OtherDevice with a NULL SERN on the row, matched by MABA number -> untouched (a
         NULL must not slip through the device check).

    The test rows use Docs from 990000001 up, far above any real Priority DOC (2.55M, 2026-12-06),
    on existing order lines taken from the data. The seeded run takes locks on the cancelled-call
    list only for the seeded Docs, so it does not block a running sync.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @R TABLE (N INT, CheckName NVARCHAR(100), Result VARCHAR(4), Seen NVARCHAR(1000));

DECLARE @Od INT = (SELECT TOP (1) OrderDetailId FROM dbo.OrderDetails WHERE OrderDetailSourceId IS NOT NULL ORDER BY OrderDetailId DESC);
DECLARE @Od2 INT = (SELECT TOP (1) OrderDetailId FROM dbo.OrderDetails WHERE OrderDetailId < @Od ORDER BY OrderDetailId DESC);
DECLARE @OdOrdi INT = (SELECT OrderDetailSourceId FROM dbo.OrderDetails WHERE OrderDetailId = @Od);
DECLARE @B INT = 990000000;

IF @Od2 IS NULL OR EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE Doc > @B)
BEGIN
    INSERT @R VALUES (0, N'preconditions', 'FAIL', N'no order lines to attach test rows to, or Docs above 990000000 are in use');
    GOTO Report;
END

CREATE TABLE #SeedCancelled (Doc INT);
CREATE TABLE #SeedLiveCalls (Doc INT, SERN INT, DOC_N INT, MBANUM NVARCHAR(100), ORDI INT);

DECLARE @CacheBefore INT = (SELECT COUNT(*) FROM dbo.PriorityCancelledServiceCalls);

BEGIN TRAN;

DECLARE @A INT, @Bd INT, @C INT, @CRepl INT, @D INT, @E INT, @F INT, @G INT, @H INT, @I INT;

/* A: cancelled, replacement by MABA number on no order line (ORDI 0), not imported */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 1, @B + 501, 91, N'9990001/1');
SET @A = SCOPE_IDENTITY();

/* B: cancelled, no MABA number, replacement on the same device + order document and order line */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 2, @B + 502, 92, NULL);
SET @Bd = SCOPE_IDENTITY();

/* C: cancelled, replacement already imported as a second row */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 3, @B + 503, 93, N'9990003/1');
SET @C = SCOPE_IDENTITY();
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 103, @B + 503, 93, N'9990003/1');
SET @CRepl = SCOPE_IDENTITY();

/* D: cancelled, no replacement */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 4, @B + 504, 94, NULL);
SET @D = SCOPE_IDENTITY();

/* E: cancelled, no replacement, but a user worked on it */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber, MainCalibratorId)
VALUES (@Od, @B + 5, @B + 505, 95, NULL, 1);
SET @E = SCOPE_IDENTITY();

/* F: cancelled, same MABA number moved to ANOTHER device */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 7, @B + 507, 97, N'9990007/1');
SET @F = SCOPE_IDENTITY();

/* G: cancelled, same device, replacement on ANOTHER order line (not in staging) */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 8, @B + 508, 98, N'9990008/1');
SET @G = SCOPE_IDENTITY();

/* H: cancelled, a clean repoint case, but the row has an MBA-911 outbox row */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 9, @B + 509, 99, N'9990009/1');
SET @H = SCOPE_IDENTITY();
INSERT dbo.PriorityStatusOutbox (Doc, StatusCode, EventKey, State, OrderDetailsItemId, EventAt)
VALUES (@B + 9, 'AC', N'MBA-1073 test', 'ReportOnly', @H, SYSUTCDATETIME());

/* I: cancelled, no SERN on the row, replacement by MABA number on no order line */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 10, @B + 510, NULL, N'9990010/1');
SET @I = SCOPE_IDENTITY();

/* Twin of A: same OrderDetailsItemId, another order line, a live Doc */
SET IDENTITY_INSERT dbo.OrderDetailsItems ON;
INSERT dbo.OrderDetailsItems (OrderDetailsItemId, OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@A, @Od2, @B + 6, @B + 506, 96, N'9990006/1');
SET IDENTITY_INSERT dbo.OrderDetailsItems OFF;

INSERT #SeedCancelled (Doc) VALUES (@B + 1), (@B + 2), (@B + 3), (@B + 4), (@B + 5), (@B + 7), (@B + 8), (@B + 9), (@B + 10);
INSERT #SeedLiveCalls (Doc, SERN, DOC_N, MBANUM, ORDI) VALUES
    (@B + 101, 91, @B + 601, N'9990001/1', 0),           /* A: same MABA number, no order line      */
    (@B + 102, 92, @B + 502, N'9990002/1', @OdOrdi),     /* B: same device + order doc, same line   */
    (@B + 103, 93, @B + 503, N'9990003/1', @OdOrdi),     /* C: already a row                        */
    (@B + 107, 77, @B + 607, N'9990007/1', 0),           /* F: same MABA number, another device     */
    (@B + 108, 98, @B + 608, N'9990008/1', 999999999),   /* G: same device, another order line      */
    (@B + 109, 99, @B + 509, N'9990009/1', @OdOrdi),     /* H: clean, but the row has an outbox row */
    (@B + 110, 100, @B + 610, N'9990010/1', 0);          /* I: row has no SERN to compare with      */

BEGIN TRY
    EXEC dbo.ReconcileCancelledServiceCalls @Apply = 1, @Quiet = 1, @UseSeededPriority = 1;
END TRY
BEGIN CATCH
    INSERT @R VALUES (0, N'apply ran', 'FAIL', CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
    IF @@TRANCOUNT > 0 ROLLBACK;
    GOTO Report;
END CATCH

/* 1 */
INSERT @R SELECT 1, N'repoint by MABA number (no order line)',
    IIF(Doc = @B + 101 AND DOC_N = @B + 601 AND IsDeleted = 0 AND IsCancelled = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', DOC_N ', DOC_N, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @A AND OrderDetailId = @Od;

/* 2 */
INSERT @R SELECT 2, N'repoint by device + order document (same line)',
    IIF(Doc = @B + 102 AND MbaReportNumber = N'9990002/1' AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', MABA ', MbaReportNumber, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Bd;

/* 3 */
INSERT @R SELECT 3, N'duplicate of an imported replacement retired',
    IIF(Doc = @B + 3 AND IsDeleted = 1 AND IsCancelled = 1, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @C;

/* 4 */
INSERT @R SELECT 4, N'no replacement retired',
    IIF(Doc = @B + 4 AND IsDeleted = 1 AND IsCancelled = 1, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @D;

/* 5 */
INSERT @R SELECT 5, N'row with app work left alone',
    IIF(Doc = @B + 5 AND IsDeleted = 0 AND IsCancelled = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @E;

/* 6 */
INSERT @R SELECT 6, N'imported replacement untouched',
    IIF(Doc = @B + 103 AND IsDeleted = 0 AND IsCancelled = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @CRepl;

/* 7 */
DECLARE @Seeded INT = (SELECT COUNT(*) FROM dbo.PriorityCancelledServiceCalls c JOIN #SeedCancelled s ON s.Doc = c.Doc);
DECLARE @CacheAfter INT = (SELECT COUNT(*) FROM dbo.PriorityCancelledServiceCalls);
INSERT @R VALUES (7, N'cancelled-call list: seeded added, real rows kept',
    IIF(@Seeded = 9 AND @CacheAfter = @CacheBefore + 9, 'PASS', 'FAIL'),
    CONCAT(N'seeded present ', @Seeded, N'/9, rows ', @CacheBefore, N' -> ', @CacheAfter));

/* 9 */
INSERT @R SELECT 9, N'same item id on another order line untouched',
    IIF(Doc = @B + 6 AND DOC_N = @B + 506 AND MbaReportNumber = N'9990006/1' AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', DOC_N ', DOC_N, N', MABA ', MbaReportNumber, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @A AND OrderDetailId = @Od2;

/* 10 */
INSERT @R SELECT 10, N'replacement on another device left alone',
    IIF(Doc = @B + 7 AND SERN = 97 AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', SERN ', SERN, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @F;

/* 11 */
INSERT @R SELECT 11, N'replacement on another order line left alone',
    IIF(Doc = @B + 8 AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @G;

/* 12 */
INSERT @R SELECT 12, N'row with an outbox row not repointed',
    IIF(Doc = @B + 9 AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @H;

/* 13 */
INSERT @R SELECT 13, N'row with no SERN not repointed by MABA number',
    IIF(Doc = @B + 10 AND SERN IS NULL AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', SERN ', ISNULL(CAST(SERN AS NVARCHAR(12)), N'NULL'), N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @I;

/* 8: a dry run must change nothing */
DECLARE @Before NVARCHAR(MAX) = (SELECT STRING_AGG(CONCAT(OrderDetailsItemId, ':', Doc, ':', IsDeleted, ':', IsCancelled), ',') WITHIN GROUP (ORDER BY OrderDetailId, OrderDetailsItemId)
                                 FROM dbo.OrderDetailsItems WHERE Doc > @B);
BEGIN TRY
    /* INSERT ... EXEC cannot take the procedure's two result sets, so the check is the state: no
       row changed, and only the five Review rows (E, F, G, H, I) are still active on a cancelled call. */
    EXEC dbo.ReconcileCancelledServiceCalls @Apply = 0, @Quiet = 1, @UseSeededPriority = 1;
    DECLARE @After NVARCHAR(MAX) = (SELECT STRING_AGG(CONCAT(OrderDetailsItemId, ':', Doc, ':', IsDeleted, ':', IsCancelled), ',') WITHIN GROUP (ORDER BY OrderDetailId, OrderDetailsItemId)
                                    FROM dbo.OrderDetailsItems WHERE Doc > @B);
    DECLARE @StillOnCancelled INT = (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
                                     JOIN #SeedCancelled c ON c.Doc = i.Doc WHERE i.IsDeleted = 0);
    INSERT @R VALUES (8, N'dry run after apply changes nothing',
        IIF(@Before = @After AND @StillOnCancelled = 5, 'PASS', 'FAIL'),
        CONCAT(N'unchanged ', IIF(@Before = @After, N'yes', N'no'), N', active rows on a cancelled call ', @StillOnCancelled, N' (expected 5: the Review rows)'));
END TRY
BEGIN CATCH
    INSERT @R VALUES (8, N'dry run after apply changes nothing', 'FAIL', CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
END CATCH

IF @@TRANCOUNT > 0 ROLLBACK;

Report:
SELECT N, CheckName, Result, Seen FROM @R ORDER BY N;
