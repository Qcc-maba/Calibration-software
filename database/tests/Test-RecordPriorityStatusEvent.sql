/*
    Tests for dbo.RecordPriorityStatusEvent                                                MBA-911
    ---------------------------------------------------------------------------------------------
    Run against a database where dbo.PriorityStatusWriteMode, dbo.PriorityStatusOutbox,
    dbo.PriorityCalibrationStatusCodes (seeded) and dbo.PriorityCalibrationStatusLog (refreshed at
    least once) are deployed. Anything other than 'PASS' in Result is a failure; 'SKIP' means the
    database has no suitable Doc for that section.

    Every write happens inside one transaction that is rolled back, so the file leaves the database
    as it found it - including the mode switch and the fake TX it adds to the log mirror. The two
    calls that are expected to THROW run in transactions of their own, because the procedure runs
    with XACT_ABORT ON and an error dooms the transaction it happens in. Each of those also sets the
    mode to ReportOnly first, so the result never depends on the database's live switch.

    Picks its own rows:
      @Item      a device whose Doc Priority shows with no calibration-software step and no TX
                 (received, not yet calibrated): the app may open it.
      @ItemMaba  a device whose Doc already has calibration-software steps (MABA 2000 owns it).
      @ItemNoDoc a device with no Doc yet.
      @Item3     a third received, not yet calibrated Doc, for Send mode and the repeat window (9),
                 and the calibration conclusion taken from its device status (10).
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(70),
                    Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(10));

DROP TABLE IF EXISTS #R;
CREATE TABLE #R (Seq INT IDENTITY, OutboxId INT, Doc INT, StatusCode CHAR(2), State VARCHAR(12),
                 Reason VARCHAR(40), IsDuplicate BIT);

DECLARE @Item INT, @Doc INT, @Item2 INT, @ItemMaba INT, @ItemNoDoc INT, @Item3 INT, @U1 INT, @U2 INT;

SELECT TOP (1) @Item = i.OrderDetailsItemId, @Doc = i.Doc
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems x WHERE x.Doc = i.Doc AND x.IsDeleted = 0) = 1
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g WHERE g.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = g.StatusCode
                  WHERE g.Doc = i.Doc AND (c.WrittenBy = 'CalibrationSoftware' OR g.StatusCode = 'TX'))
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;

/* a second one, for the unseeded-codes checks */
SELECT TOP (1) @Item2 = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL AND i.Doc <> @Doc
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems x WHERE x.Doc = i.Doc AND x.IsDeleted = 0) = 1
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g WHERE g.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = g.StatusCode
                  WHERE g.Doc = i.Doc AND (c.WrittenBy = 'CalibrationSoftware' OR g.StatusCode = 'TX'))
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;

SELECT TOP (1) @ItemMaba = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
              WHERE g.Doc = i.Doc AND g.StatusCode = 'GR')
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;

/* a third one, for Send mode and the repeat window */
SELECT TOP (1) @Item3 = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL AND i.Doc <> @Doc
  AND i.OrderDetailsItemId <> ISNULL(@Item2, -1)
  AND i.Doc <> ISNULL((SELECT Doc FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item2), -1)
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems x WHERE x.Doc = i.Doc AND x.IsDeleted = 0) = 1
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g WHERE g.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = g.StatusCode
                  WHERE g.Doc = i.Doc AND (c.WrittenBy = 'CalibrationSoftware' OR g.StatusCode = 'TX'))
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;

SELECT TOP (1) @U1 = ID FROM dbo.Users ORDER BY ID;
SELECT TOP (1) @U2 = ID FROM dbo.Users WHERE ID > @U1 ORDER BY ID;

SELECT TOP (1) @ItemNoDoc = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NULL
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @Err NVARCHAR(400), @Before INT, @After INT, @FirstAC INT;

BEGIN TRAN;

/* Every test runs in ReportOnly, whatever the database is set to. */
UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;

IF @Item IS NULL
    INSERT @Out VALUES (N'setup', N'a received, not yet calibrated Doc to open', N'found', N'none', N'SKIP');
ELSE
BEGIN
    /* ---- 1. opening, idempotency ------------------------------------------------------------- */
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'AC', @EventKey = N't:ac:1';
    SELECT TOP (1) @FirstAC = OutboxId FROM #R ORDER BY Seq DESC;
    INSERT @Out SELECT TOP 1 N'1 open', N'AC is accepted', N'ReportOnly', State,
           CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'AC', @EventKey = N't:ac:1';
    INSERT @Out SELECT TOP 1 N'1 open', N'same key again returns the first row', N'duplicate of first',
           CONCAT(State, N' dup=', IsDuplicate),
           CASE WHEN IsDuplicate = 1 AND OutboxId = @FirstAC THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'ac', @EventKey = N't:ac:2';
    INSERT @Out SELECT TOP 1 N'1 open', N'a second AC (lower case code) is refused', N'ACAlreadyRecorded', Reason,
           CASE WHEN Reason = 'ACAlreadyRecorded' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    /* ---- 2. report and signatures ------------------------------------------------------------ */
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H1', @EventKey = N't:h1:0';
    INSERT @Out SELECT TOP 1 N'2 report', N'H1 before any report is refused', N'H1WithoutReport', Reason,
           CASE WHEN Reason = 'H1WithoutReport' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'GR', @EventKey = N't:gr:1';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'CD', @EventKey = N't:cd:1';
    INSERT @Out SELECT N'2 report', N'GR and the first CD are accepted', N'2 x ReportOnly',
           CONCAT(SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END), N' x ReportOnly'),
           CASE WHEN SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END) = 2 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 2 State FROM #R ORDER BY Seq DESC) AS t;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'CD', @EventKey = N't:cd:2';
    INSERT @Out SELECT TOP 1 N'2 report', N'a second CD is refused', N'CDAlreadyRecorded', Reason,
           CASE WHEN Reason = 'CDAlreadyRecorded' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H2', @EventKey = N't:h2:0';
    INSERT @Out SELECT TOP 1 N'2 report', N'H2 before H1 is refused', N'H2WithoutH1', Reason,
           CASE WHEN Reason = 'H2WithoutH1' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H1', @EventKey = N't:h1:1';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'HR', @EventKey = N't:hr:1';
    INSERT @Out SELECT N'2 report', N'H1, then a rejection, are accepted', N'2 x ReportOnly',
           CONCAT(SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END), N' x ReportOnly'),
           CASE WHEN SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END) = 2 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 2 State FROM #R ORDER BY Seq DESC) AS t;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H1', @EventKey = N't:h1:2';
    INSERT @Out SELECT TOP 1 N'2 report', N'after HR, H1 needs a new report first', N'H1WithoutReport', Reason,
           CASE WHEN Reason = 'H1WithoutReport' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'GR', @EventKey = N't:gr:2';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H1', @EventKey = N't:h1:2';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H2', @EventKey = N't:h2:1';
    INSERT @Out SELECT N'2 report', N'regenerated report, H1 (same key, now allowed), H2', N'3 x ReportOnly',
           CONCAT(SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END), N' x ReportOnly'),
           CASE WHEN SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END) = 3 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 3 State FROM #R ORDER BY Seq DESC) AS t;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'HR', @EventKey = N't:hr:2';
    INSERT @Out SELECT TOP 1 N'2 report', N'HR after the second signature is refused', N'HRWithoutH1', Reason,
           CASE WHEN Reason = 'HRWithoutH1' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'TX', @EventKey = N't:tx:1';
    INSERT @Out SELECT TOP 1 N'2 report', N'TX is Priority''s own code', N'NotAppCode', Reason,
           CASE WHEN Reason = 'NotAppCode' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    /* ---- 3. holds ------------------------------------------------------------------------------ */
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'DC', @EventKey = N't:dc:1';
    INSERT @Out SELECT TOP 1 N'3 hold', N'on hold (customer) is accepted', N'ReportOnly', State,
           CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'DM', @EventKey = N't:dm:1';
    INSERT @Out SELECT TOP 1 N'3 hold', N'a second hold is refused', N'AlreadyOnHold', Reason,
           CASE WHEN Reason = 'AlreadyOnHold' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'FC', @EventKey = N't:fc:1';
    INSERT @Out SELECT TOP 1 N'3 hold', N'resume is accepted', N'ReportOnly', State,
           CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'FC', @EventKey = N't:fc:2';
    INSERT @Out SELECT TOP 1 N'3 hold', N'resume when not on hold is refused', N'NotOnHold', Reason,
           CASE WHEN Reason = 'NotOnHold' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    /* ---- 4. after TX: only update reports ------------------------------------------------------ */
    INSERT INTO dbo.PriorityCalibrationStatusLog (Doc, Kline, StatusCode, StatusDate, LoadedAt)
    VALUES (@Doc, 9999, 'TX', SYSUTCDATETIME(), SYSUTCDATETIME());   /* rolled back with everything else */

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'GR', @EventKey = N't:gr:3';
    INSERT @Out SELECT TOP 1 N'4 after TX', N'a normal report after TX is refused', N'LockedAfterTX', Reason,
           CASE WHEN Reason = 'LockedAfterTX' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'UG', @EventKey = N't:ug:0';
    INSERT @Out SELECT TOP 1 N'4 after TX', N'update report generated before opened', N'UGWithoutUC', Reason,
           CASE WHEN Reason = 'UGWithoutUC' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'UC', @EventKey = N't:uc:1',
                                                 @UpdateReportNumber = N'a';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'UG', @EventKey = N't:ug:1',
                                                 @UpdateReportNumber = N'a';
    INSERT @Out SELECT N'4 after TX', N'update report opened, then generated', N'2 x ReportOnly',
           CONCAT(SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END), N' x ReportOnly'),
           CASE WHEN SUM(CASE WHEN State = 'ReportOnly' THEN 1 ELSE 0 END) = 2 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 2 State FROM #R ORDER BY Seq DESC) AS t;

    /* PR #50 review: an update report is signed like any other, TX or not. */
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H1', @EventKey = N't:h1:u1';
    INSERT @Out SELECT TOP 1 N'4 after TX', N'first signature of the update report', N'ReportOnly', CONCAT(State, N' ', Reason),
           CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'H2', @EventKey = N't:h2:u1';
    INSERT @Out SELECT TOP 1 N'4 after TX', N'second signature of the update report', N'ReportOnly', CONCAT(State, N' ', Reason),
           CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    /* ---- 5. the record ------------------------------------------------------------------------- */
    INSERT @Out SELECT N'5 record', N'every non-duplicate call left one row, refusals included',
           CONCAT((SELECT COUNT(*) FROM #R WHERE IsDuplicate = 0), N' rows'),
           CONCAT(COUNT(*), N' rows'),
           CASE WHEN COUNT(*) = (SELECT COUNT(*) FROM #R WHERE IsDuplicate = 0) THEN N'PASS' ELSE N'FAIL' END
    FROM dbo.PriorityStatusOutbox WHERE Doc = @Doc;

    INSERT @Out SELECT N'5 record', N'the update report number is carried', N'a',
           MAX(UpdateReportNumber),
           CASE WHEN MAX(UpdateReportNumber) = N'a' THEN N'PASS' ELSE N'FAIL' END
    FROM dbo.PriorityStatusOutbox WHERE Doc = @Doc AND StatusCode = 'UG' AND State = 'ReportOnly';

    /* ---- 6. the switch ------------------------------------------------------------------------- */
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Off' WHERE Id = 1;
    SELECT @Before = COUNT(*) FROM dbo.PriorityStatusOutbox;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'UC', @EventKey = N't:uc:off';
    SELECT @After = COUNT(*) FROM dbo.PriorityStatusOutbox;
    INSERT @Out SELECT TOP 1 N'6 switch', N'Off records nothing', N'Off, 0 new rows',
           CONCAT(State, N', ', @After - @Before, N' new rows'),
           CASE WHEN State = 'Off' AND @After = @Before THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
END

/* ---- 9. Send mode, and the repeat window ---------------------------------------------------------- */
IF @Item3 IS NULL OR @U2 IS NULL
    INSERT @Out VALUES (N'9 send', N'a third received Doc and two users', N'found', N'none', N'SKIP');
ELSE
BEGIN
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Send' WHERE Id = 1;

    IF @Item IS NOT NULL
    BEGIN
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'UC', @EventKey = N't:send:old';
        INSERT @Out SELECT TOP 1 N'9 send', N'a calibration opened in ReportOnly stays ReportOnly', N'ReportOnly',
               CONCAT(State, N' ', Reason), CASE WHEN State = 'ReportOnly' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    END

    /* The summary screen's verdict, as the device status (by name: the ids differ between servers). */
    UPDATE dbo.OrderDetailsItems
    SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'TestedMetTheStandard'),
        CalibrationConclusion = NULL   /* MBA-1074: a saved verdict would win over the status */
    WHERE OrderDetailsItemId = @Item3;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'AC', @EventKey = N's:ac', @UserId = @U1;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'GR', @EventKey = N's:gr:1', @UserId = @U1;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'CD', @EventKey = N's:gr:1', @UserId = @U1;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'H1', @EventKey = N's:h1:1', @UserId = @U1;
    INSERT @Out SELECT N'9 send', N'opened in Send mode: AC, GR, CD, H1 wait for the sender', N'4 x Pending',
           CONCAT(SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END), N' x Pending'),
           CASE WHEN SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END) = 4 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 4 State FROM #R ORDER BY Seq DESC) AS t;

    /* The conclusion: GR takes it from the device status, H1 repeats it, AC and CD carry none. */
    INSERT @Out SELECT N'10 conclusion', N'met the standard: GR 99, H1 99, AC and CD none', N'AC- GR99 CD- H199',
           STRING_AGG(CONCAT(o.StatusCode, ISNULL(o.Conclusion, '-')), ' ') WITHIN GROUP (ORDER BY o.OutboxId),
           CASE WHEN STRING_AGG(CONCAT(o.StatusCode, ISNULL(o.Conclusion, '-')), ' ') WITHIN GROUP (ORDER BY o.OutboxId)
                     = 'AC- GR99 CD- H199' THEN N'PASS' ELSE N'FAIL' END
    FROM dbo.PriorityStatusOutbox AS o
    WHERE o.OutboxId IN (SELECT TOP 4 OutboxId FROM #R ORDER BY Seq DESC);

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'GR', @EventKey = N's:gr:2', @UserId = @U1;
    INSERT @Out SELECT TOP 1 N'9 send', N'the same user''s second Send at once: GR refused', N'RepeatedWithinWindow', Reason,
           CASE WHEN Reason = 'RepeatedWithinWindow' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'H1', @EventKey = N's:h1:2', @UserId = @U1;
    INSERT @Out SELECT TOP 1 N'9 send', N'... and its H1 too', N'H1WithoutReport', Reason,
           CASE WHEN Reason = 'H1WithoutReport' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'HR', @EventKey = N's:hr:1', @UserId = @U2;
    /* Recalibrated after the rejection: now it fails. */
    UPDATE dbo.OrderDetailsItems
    SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'TestedDidn''tMeetTheStandards')
    WHERE OrderDetailsItemId = @Item3;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'GR', @EventKey = N's:gr:3', @UserId = @U1;
    INSERT @Out SELECT N'9 send', N'rejected, then regenerated at once: a real second GR', N'2 x Pending',
           CONCAT(SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END), N' x Pending'),
           CASE WHEN SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END) = 2 THEN N'PASS' ELSE N'FAIL' END
    FROM (SELECT TOP 2 State FROM #R ORDER BY Seq DESC) AS t;
    INSERT @Out SELECT TOP 1 N'10 conclusion', N'the new report takes the new verdict: did not meet', N'37',
           ISNULL(o.Conclusion, N'(none)'), CASE WHEN o.Conclusion = '37' THEN N'PASS' ELSE N'FAIL' END
    FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;

    /* The validator moves the device on: H1 still repeats the conclusion of the report it signs.
       Meanwhile sending is paused (ReportOnly): a calibration already being sent keeps its steps. */
    UPDATE dbo.OrderDetailsItems
    SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'AwaitingCalibration')
    WHERE OrderDetailsItemId = @Item3;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'H1', @EventKey = N's:h1:3', @UserId = @U1;
    INSERT @Out SELECT TOP 1 N'10 conclusion', N'H1 repeats its report''s conclusion after the status moved', N'Pending 37',
           CONCAT(o.State, N' ', ISNULL(o.Conclusion, N'(none)')),
           CASE WHEN o.State = 'Pending' AND o.Conclusion = '37' THEN N'PASS' ELSE N'FAIL' END
    FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;
    INSERT @Out SELECT TOP 1 N'9 send', N'sending paused (ReportOnly): its steps still wait for the sender', N'Pending',
           o.State, CASE WHEN o.State = 'Pending' THEN N'PASS' ELSE N'FAIL' END
    FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Send' WHERE Id = 1;

    /* A refused step carries none. */
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'UG', @EventKey = N's:ug:1', @UserId = @U1;
    INSERT @Out SELECT TOP 1 N'10 conclusion', N'a refused UG carries none', N'Refused (none)',
           CONCAT(o.State, N' ', ISNULL(o.Conclusion, N'(none)')),
           CASE WHEN o.State = 'Refused' AND o.Conclusion IS NULL THEN N'PASS' ELSE N'FAIL' END
    FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;

    /* Rejected again and regenerated while the device has no verdict: the GR carries none. And
       Priority rejected the AC on its first try (it retries for 72 hours): the steps still wait. */
    UPDATE dbo.PriorityStatusOutbox SET State = 'Rejected'
    WHERE Doc = (SELECT Doc FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item3 AND IsDeleted = 0) AND StatusCode = 'AC';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'HR', @EventKey = N's:hr:2', @UserId = @U2;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item3, @StatusCode = 'GR', @EventKey = N's:gr:4', @UserId = @U2;
    /* (This HR repeats s:hr:1 inside two minutes with only GR / H1 between: RepeatedWithinWindow.) */
    INSERT @Out SELECT TOP 1 N'9 send', N'AC rejected by Priority for now: a new GR still waits', N'Pending',
           State, CASE WHEN State = 'Pending' THEN N'PASS' ELSE N'FAIL' END
    FROM #R ORDER BY Seq DESC;
    INSERT @Out SELECT TOP 1 N'10 conclusion', N'a GR with no verdict on the device carries none', N'Pending (none)',
           CONCAT(o.State, N' ', ISNULL(o.Conclusion, N'(none)')),
           CASE WHEN o.State = 'Pending' AND o.Conclusion IS NULL THEN N'PASS' ELSE N'FAIL' END
    FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;

    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
END

/* ---- 7. ownership ------------------------------------------------------------------------------ */
IF @ItemMaba IS NULL
    INSERT @Out VALUES (N'7 ownership', N'a Doc MABA 2000 has already worked on', N'found', N'none', N'SKIP');
ELSE
BEGIN
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @ItemMaba, @StatusCode = 'AC', @EventKey = N't:own:ac';
    INSERT @Out SELECT TOP 1 N'7 ownership', N'opening a Doc MABA 2000 already worked on', N'OwnedByMABA2000', Reason,
           CASE WHEN Reason = 'OwnedByMABA2000' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @ItemMaba, @StatusCode = 'GR', @EventKey = N't:own:gr';
    INSERT @Out SELECT TOP 1 N'7 ownership', N'any other step on it', N'NotOpenedInApp', Reason,
           CASE WHEN Reason = 'NotOpenedInApp' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
END

IF @ItemNoDoc IS NULL
    INSERT @Out VALUES (N'7 ownership', N'a device with no Doc', N'found', N'none', N'SKIP');
ELSE
BEGIN
    SELECT @Before = COUNT(*) FROM dbo.PriorityStatusOutbox;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @ItemNoDoc, @StatusCode = 'AC', @EventKey = N't:nodoc';
    SELECT @After = COUNT(*) FROM dbo.PriorityStatusOutbox;
    INSERT @Out SELECT TOP 1 N'7 ownership', N'a device with no Doc is refused, not recorded', N'NoDoc, 0 new rows',
           CONCAT(Reason, N', ', @After - @Before, N' new rows'),
           CASE WHEN Reason = 'NoDoc' AND @After = @Before THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
END

/* ---- 7b. unseeded codes fail closed ------------------------------------------------------------ */
IF @Item2 IS NULL
    INSERT @Out VALUES (N'7 ownership', N'a second received, not yet calibrated Doc', N'found', N'none', N'SKIP');
ELSE
BEGIN
    /* The seed ran, but which program writes a code is unknown: opening must be refused. */
    UPDATE dbo.PriorityCalibrationStatusCodes SET WrittenBy = 'Unknown';
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item2, @StatusCode = 'AC', @EventKey = N't:unk:1';
    INSERT @Out SELECT TOP 1 N'7 ownership', N'codes not described: opening is refused (fails closed)', N'OwnedByMABA2000', Reason,
           CASE WHEN Reason = 'OwnedByMABA2000' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;

    /* The seed never ran at all: no code is marked as the app's. */
    UPDATE dbo.PriorityCalibrationStatusCodes SET AppMayWrite = 0;
    INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item2, @StatusCode = 'AC', @EventKey = N't:unk:2';
    INSERT @Out SELECT TOP 1 N'7 ownership', N'seed never ran: every code is refused', N'NotAppCode', Reason,
           CASE WHEN Reason = 'NotAppCode' THEN N'PASS' ELSE N'FAIL' END FROM #R ORDER BY Seq DESC;
END

ROLLBACK;

/* ---- 8. broken calls throw, each in its own transaction ------------------------------------------ */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;   /* not the live mode: Off returns before the checks */
    EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = -1, @StatusCode = 'AC', @EventKey = N't:x';
    ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'unknown device row throws', N'error 51000', N'no error', N'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'unknown device row throws', N'error 51000',
                        CONCAT(N'error ', ERROR_NUMBER()),
                        CASE WHEN ERROR_NUMBER() = 51000 THEN N'PASS' ELSE N'FAIL' END);
END CATCH

BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
    EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'AC', @EventKey = N'  ';
    ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'an empty EventKey throws', N'error 51000', N'no error', N'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'an empty EventKey throws', N'error 51000',
                        CONCAT(N'error ', ERROR_NUMBER()),
                        CASE WHEN ERROR_NUMBER() = 51000 THEN N'PASS' ELSE N'FAIL' END);
END CATCH

BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
    EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @Item, @StatusCode = 'GRX', @EventKey = N't:grx';
    ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'a three-letter code throws, not cut to GR', N'error 51000', N'no error', N'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'a three-letter code throws, not cut to GR', N'error 51000',
                        CONCAT(N'error ', ERROR_NUMBER()),
                        CASE WHEN ERROR_NUMBER() = 51000 THEN N'PASS' ELSE N'FAIL' END);
END CATCH

BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Sending' WHERE Id = 1;
    ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'the switch refuses an unknown mode', N'error 547', N'no error', N'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (N'8 errors', N'the switch refuses an unknown mode', N'error 547',
                        CONCAT(N'error ', ERROR_NUMBER()),
                        CASE WHEN ERROR_NUMBER() = 547 THEN N'PASS' ELSE N'FAIL' END);
END CATCH

SELECT Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
SELECT SUM(CASE WHEN Result = N'PASS' THEN 1 ELSE 0 END) AS Passed,
       SUM(CASE WHEN Result = N'FAIL' THEN 1 ELSE 0 END) AS Failed,
       SUM(CASE WHEN Result = N'SKIP' THEN 1 ELSE 0 END) AS Skipped
FROM @Out;
