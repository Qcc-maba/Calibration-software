/*
    Test-ReconcileCancelledServiceCalls                                                MBA-1073
    ---------------------------------------------------------------------------------------------
    dbo.ReconcileCancelledServiceCalls moves device rows off cancelled Priority service calls.
    Runs it with @UseSeededPriority = 1, so the Priority answers are the ones seeded below and the
    linked server is not read. Writes inside a transaction and rolls everything back. Returns one
    row per check: PASS / FAIL and what was seen.

      1. Repoint by MABA number: the row takes the replacement's Doc and DOC_N.
      2. Repoint by device + order document: a row with no MABA number takes the replacement's Doc
         and its MABA number.
      3. Retire-Imported: the replacement is already a row -> IsCancelled = 1, IsDeleted = 1.
      4. Retire-NoReplacement: no live call -> IsCancelled = 1, IsDeleted = 1.
      5. Review-AppWork: same as 4 but someone worked on the row -> left untouched.
      6. The replacement row of check 3 is left untouched.
      7. dbo.PriorityCancelledServiceCalls holds exactly the seeded cancelled calls.
      8. A dry run (@Apply = 0) after the apply writes nothing and finds nothing left to repoint or
         retire: the Review-AppWork row is still the only active row on a cancelled call.
      9. A row sharing row A's OrderDetailsItemId on another order line is untouched. The id alone
         is not unique (STAGE has one such pair, 2026-12-06); the procedure must key on
         (OrderDetailId, OrderDetailsItemId).

    The test rows use Docs from 990000001 up, far above any real Priority DOC (2.55M, 2026-12-06),
    on an existing order line taken from the data, so it runs on STAGE, PROD or a local copy.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @R TABLE (N INT, CheckName NVARCHAR(100), Result VARCHAR(4), Seen NVARCHAR(1000));

DECLARE @Od INT = (SELECT TOP (1) OrderDetailId FROM dbo.OrderDetails ORDER BY OrderDetailId DESC);
DECLARE @Od2 INT = (SELECT TOP (1) OrderDetailId FROM dbo.OrderDetails WHERE OrderDetailId < @Od ORDER BY OrderDetailId DESC);
DECLARE @B INT = 990000000;

IF @Od2 IS NULL OR EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE Doc > @B)
BEGIN
    INSERT @R VALUES (0, N'preconditions', 'FAIL', N'no order line to attach test rows to, or Docs above 990000000 are in use');
    GOTO Report;
END

CREATE TABLE #SeedCancelled (Doc INT);
CREATE TABLE #SeedLiveCalls (Doc INT, SERN INT, DOC_N INT, MBANUM NVARCHAR(100));

BEGIN TRAN;

DECLARE @A INT, @Bd INT, @C INT, @CRepl INT, @D INT, @E INT;

/* A: cancelled, replacement by MABA number, not imported */
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@Od, @B + 1, @B + 501, 91, N'9990001/1');
SET @A = SCOPE_IDENTITY();

/* B: cancelled, no MABA number, replacement on the same device + order document */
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
INSERT dbo.OrderDetailsItems (OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber, UpdateUserID)
VALUES (@Od, @B + 5, @B + 505, 95, NULL, 1);
SET @E = SCOPE_IDENTITY();

/* Twin of A: same OrderDetailsItemId, another order line, a live Doc */
SET IDENTITY_INSERT dbo.OrderDetailsItems ON;
INSERT dbo.OrderDetailsItems (OrderDetailsItemId, OrderDetailId, Doc, DOC_N, SERN, MbaReportNumber)
VALUES (@A, @Od2, @B + 6, @B + 506, 96, N'9990006/1');
SET IDENTITY_INSERT dbo.OrderDetailsItems OFF;

INSERT #SeedCancelled (Doc) VALUES (@B + 1), (@B + 2), (@B + 3), (@B + 4), (@B + 5);
INSERT #SeedLiveCalls (Doc, SERN, DOC_N, MBANUM) VALUES
    (@B + 101, 91, @B + 601, N'9990001/1'),      /* A's replacement: same MABA number, other order doc */
    (@B + 102, 92, @B + 502, N'9990002/1'),      /* B's replacement: same device + order doc            */
    (@B + 103, 93, @B + 503, N'9990003/1');      /* C's replacement, already a row                      */

BEGIN TRY
    EXEC dbo.ReconcileCancelledServiceCalls @Apply = 1, @Quiet = 1, @UseSeededPriority = 1;
END TRY
BEGIN CATCH
    INSERT @R VALUES (0, N'apply ran', 'FAIL', CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
    IF @@TRANCOUNT > 0 ROLLBACK;
    GOTO Report;
END CATCH

/* 1 */
INSERT @R SELECT 1, N'repoint by MABA number',
    IIF(Doc = @B + 101 AND DOC_N = @B + 601 AND IsDeleted = 0 AND IsCancelled = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', DOC_N ', DOC_N, N', deleted ', IsDeleted, N', cancelled ', IsCancelled)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @A AND OrderDetailId = @Od;

/* 9 */
INSERT @R SELECT 9, N'same item id on another order line untouched',
    IIF(Doc = @B + 6 AND DOC_N = @B + 506 AND MbaReportNumber = N'9990006/1' AND IsDeleted = 0, 'PASS', 'FAIL'),
    CONCAT(N'Doc ', Doc, N', DOC_N ', DOC_N, N', MABA ', MbaReportNumber, N', deleted ', IsDeleted)
FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @A AND OrderDetailId = @Od2;

/* 2 */
INSERT @R SELECT 2, N'repoint by device + order document',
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
INSERT @R SELECT 7, N'cancelled-call cache = the seeded calls',
    IIF(COUNT(*) = 5 AND MIN(Doc) = @B + 1 AND MAX(Doc) = @B + 5, 'PASS', 'FAIL'),
    CONCAT(COUNT(*), N' rows, ', MIN(Doc), N'..', MAX(Doc))
FROM dbo.PriorityCancelledServiceCalls;

/* 8: a dry run must change nothing */
DECLARE @Before NVARCHAR(MAX) = (SELECT STRING_AGG(CONCAT(OrderDetailsItemId, ':', Doc, ':', IsDeleted, ':', IsCancelled), ',') WITHIN GROUP (ORDER BY OrderDetailId, OrderDetailsItemId)
                                 FROM dbo.OrderDetailsItems WHERE Doc > @B);
BEGIN TRY
    /* INSERT ... EXEC cannot take the procedure's two result sets, so the check is the state: no
       row changed, and only the app-work row is still active on a cancelled call. */
    EXEC dbo.ReconcileCancelledServiceCalls @Apply = 0, @Quiet = 1, @UseSeededPriority = 1;
    DECLARE @After NVARCHAR(MAX) = (SELECT STRING_AGG(CONCAT(OrderDetailsItemId, ':', Doc, ':', IsDeleted, ':', IsCancelled), ',') WITHIN GROUP (ORDER BY OrderDetailId, OrderDetailsItemId)
                                    FROM dbo.OrderDetailsItems WHERE Doc > @B);
    DECLARE @StillOnCancelled INT = (SELECT COUNT(*) FROM dbo.OrderDetailsItems i
                                     JOIN #SeedCancelled c ON c.Doc = i.Doc WHERE i.IsDeleted = 0);
    INSERT @R VALUES (8, N'dry run after apply changes nothing',
        IIF(@Before = @After AND @StillOnCancelled = 1, 'PASS', 'FAIL'),
        CONCAT(N'unchanged ', IIF(@Before = @After, N'yes', N'no'), N', active rows on a cancelled call ', @StillOnCancelled, N' (expected 1: the app-work row)'));
END TRY
BEGIN CATCH
    INSERT @R VALUES (8, N'dry run after apply changes nothing', 'FAIL', CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE()));
END CATCH

IF @@TRANCOUNT > 0 ROLLBACK;

Report:
SELECT N, CheckName, Result, Seen FROM @R ORDER BY N;
