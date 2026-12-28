/*
    Tests for the calibration verdict column                                               MBA-1074
    ---------------------------------------------------------------------------------------------
    dbo.OrderDetailsItems.CalibrationConclusion (the type and its check constraint), the procedure
    that writes it - dbo.AssignProductIdentificationData (@CalibrationConclusion: saved, NULL leaves
    it, an unknown code is refused, a signed report keeps its verdict) - and the one that reads it,
    dbo.RecordPriorityStatusEvent (GR takes the column before the device status; H1 repeats it; a
    line with no saved verdict falls back to the status).

    Run against a database where the column, both procedures, dbo.PriorityStatusWriteMode,
    dbo.PriorityStatusOutbox, dbo.PriorityCalibrationStatusCodes (seeded) and
    dbo.PriorityCalibrationStatusLog (refreshed at least once) are deployed. Anything other than
    'PASS' in Result is a failure; 'SKIP' says why. Every write is rolled back, including the mode
    switch. Each expected refusal runs in a transaction of its own (XACT_ABORT ON dooms the one it
    happens in).

    The procedures under test return result sets of their own, so read the LAST one. Run with
    `sqlcmd -I -f 65001 -i Test-CalibrationConclusion.sql` (-I: the procedures need QUOTED_IDENTIFIER ON).
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(120), Actual NVARCHAR(300),
                    Result NVARCHAR(10));

DROP TABLE IF EXISTS #R;
CREATE TABLE #R (Seq INT IDENTITY, OutboxId INT, Doc INT, StatusCode CHAR(2), State VARCHAR(12),
                 Reason VARCHAR(40), IsDuplicate BIT);

DECLARE @Err NVARCHAR(400), @V NVARCHAR(300);

/* ---- the column ------------------------------------------------------------------------------- */
SELECT @V = CONCAT(TYPE_NAME(c.user_type_id), '(', c.max_length, ') nullable=', c.is_nullable)
FROM sys.columns AS c WHERE c.object_id = OBJECT_ID('dbo.OrderDetailsItems') AND c.name = 'CalibrationConclusion';
INSERT @Out SELECT N'OrderDetailsItems.CalibrationConclusion is a nullable varchar(2)', N'varchar(2) nullable=1', @V,
       IIF(@V = N'varchar(2) nullable=1', N'PASS', N'FAIL');

SET @V = (SELECT CONCAT(is_disabled, '/', is_not_trusted) FROM sys.check_constraints
          WHERE name = 'CK_OrderDetailsItems_CalibrationConclusion');
INSERT @Out SELECT N'its check constraint is enabled and trusted', N'0/0', ISNULL(@V, N'(missing)'),
       IIF(@V = N'0/0', N'PASS', N'FAIL');

/* ---- the writer: dbo.AssignProductIdentificationData ------------------------------------------ */
DECLARE @Email NVARCHAR(255), @Od INT, @Item INT;
SELECT TOP (1) @Email = u.Email
FROM dbo.Users AS u
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;
SELECT TOP (1) @Od = i.OrderDetailId, @Item = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.RemarksLockedDate IS NULL
ORDER BY i.OrderDetailsItemId DESC;

IF @Email IS NULL OR @Item IS NULL
    INSERT @Out VALUES (N'writer', N'a user and an unsigned line', N'none found', N'SKIP');
ELSE
BEGIN
    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '45';
        SELECT @V = CalibrationConclusion FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @VisualCheck = N'MBA-1074 test';
        SELECT @V = CONCAT(@V, '/', CalibrationConclusion) FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '40';
        SELECT @V = CONCAT(@V, '/', CalibrationConclusion) FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'a verdict is saved, NULL leaves it, a new report replaces it', N'45/45/40',
           ISNULL(@Err, @V), IIF(@Err IS NULL AND @V = N'45/45/40', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '33';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'a code Priority does not take from the app (33) is refused',
           N'CalibrationConclusion must be one of 99, 37, 38, 39, 40, 45.', ISNULL(@Err, N'(no error)'),
           IIF(@Err = N'CalibrationConclusion must be one of 99, 37, 38, 39, 40, 45.', N'PASS', N'FAIL');

    /* review of PR #175: a VARCHAR(2) parameter would cut '999' to '99' and save it as "met" */
    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '999';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'a longer code (999) is refused, not cut to 99',
           N'CalibrationConclusion must be one of 99, 37, 38, 39, 40, 45.', ISNULL(@Err, N'(no error)'),
           IIF(@Err = N'CalibrationConclusion must be one of 99, 37, 38, 39, 40, 45.', N'PASS', N'FAIL');

    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '99';
        UPDATE dbo.OrderDetailsItems SET RemarksLockedDate = SYSDATETIME()   /* signed */
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @CalibrationConclusion = '37';
        SELECT @V = CalibrationConclusion FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'a signed report keeps its verdict, without an error', N'99',
           ISNULL(@Err, @V), IIF(@Err IS NULL AND @V = N'99', N'PASS', N'FAIL');
END;

/* ---- the reader: dbo.RecordPriorityStatusEvent ------------------------------------------------ */
/* a received, not yet calibrated Doc nobody has reported for: the app may open it */
DECLARE @PItem INT, @U1 INT;
SELECT TOP (1) @PItem = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems x WHERE x.Doc = i.Doc AND x.IsDeleted = 0) = 1
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g WHERE g.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = g.StatusCode
                  WHERE g.Doc = i.Doc AND (c.WrittenBy = 'CalibrationSoftware' OR g.StatusCode = 'TX'))
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;
SELECT TOP (1) @U1 = ID FROM dbo.Users ORDER BY ID;

IF @PItem IS NULL
    INSERT @Out VALUES (N'reader', N'a received Doc nobody has reported for', N'none found', N'SKIP');
ELSE
BEGIN
    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Send' WHERE Id = 1;
        /* the device status says "met"; the report's verdict says "multiple conclusions" */
        UPDATE dbo.OrderDetailsItems
        SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'TestedMetTheStandard'),
            CalibrationConclusion = '45'
        WHERE OrderDetailsItemId = @PItem;

        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'AC', @EventKey = N'c:ac', @UserId = @U1;
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'GR', @EventKey = N'c:gr:1', @UserId = @U1;
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'CD', @EventKey = N'c:gr:1', @UserId = @U1;
        /* MBA-918 moves the device on before the signature: the verdict stays */
        UPDATE dbo.OrderDetailsItems
        SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'AwaitingCalibration')
        WHERE OrderDetailsItemId = @PItem;
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'H1', @EventKey = N'c:h1:1', @UserId = @U1;

        SELECT @V = STRING_AGG(CONCAT(o.StatusCode, ISNULL(o.Conclusion, '-')), ' ') WITHIN GROUP (ORDER BY o.OutboxId)
        FROM dbo.PriorityStatusOutbox AS o WHERE o.OutboxId IN (SELECT OutboxId FROM #R);
        INSERT @Out SELECT N'GR takes the saved verdict before the device status; H1 repeats it',
               N'AC- GR45 CD- H145', ISNULL(@V, N'(none)'), IIF(@V = N'AC- GR45 CD- H145', N'PASS', N'FAIL');

        /* rejected, regenerated as a line with no saved verdict: back to the device status */
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'HR', @EventKey = N'c:hr:1', @UserId = @U1;
        UPDATE dbo.OrderDetailsItems
        SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'CannotBeDetermined'),
            CalibrationConclusion = NULL
        WHERE OrderDetailsItemId = @PItem;
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'GR', @EventKey = N'c:gr:2', @UserId = @U1;
        SELECT TOP (1) @V = CONCAT(o.State, ' ', ISNULL(o.Conclusion, '(none)'))
        FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;
        INSERT @Out SELECT N'no saved verdict: GR falls back to the device status', N'Pending 39', @V,
               IIF(@V = N'Pending 39', N'PASS', N'FAIL');

        /* review of PR #175: sent again at once - the same verdict is a repeat, another one a correction */
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'GR', @EventKey = N'c:gr:3', @UserId = @U1;
        SELECT TOP (1) @V = CONCAT(o.State, ' ', ISNULL(o.Reason, '-'))
        FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;
        UPDATE dbo.OrderDetailsItems SET CalibrationConclusion = '37' WHERE OrderDetailsItemId = @PItem;
        INSERT #R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @PItem, @StatusCode = 'GR', @EventKey = N'c:gr:4', @UserId = @U1;
        SELECT TOP (1) @V = CONCAT(@V, ' / ', o.State, ' ', ISNULL(o.Conclusion, '(none)'))
        FROM #R AS r JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = r.OutboxId ORDER BY r.Seq DESC;
        INSERT @Out SELECT N'within 2 minutes: same verdict refused as a repeat, a corrected one is sent',
               N'Refused RepeatedWithinWindow / Pending 37', @V,
               IIF(@V = N'Refused RepeatedWithinWindow / Pending 37', N'PASS', N'FAIL');
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'RecordPriorityStatusEvent round trip', N'no error', @Err, N'FAIL';
    END CATCH;
END;

/* ---- the result the screens show: dbo.fnCalibrationConclusion -------------------------------- */
/* a line with a Doc that the app has not reported for and that has no correction */
DECLARE @FItem INT, @FDoc INT, @FOd INT;
SELECT TOP (1) @FItem = i.OrderDetailsItemId, @FDoc = i.Doc, @FOd = i.OrderDetailId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision rv
                  WHERE rv.OrderDetailId = i.OrderDetailId AND rv.OrderDetailsItemId = i.OrderDetailsItemId)
ORDER BY i.OrderDetailsItemId DESC;

IF @FItem IS NULL
    INSERT @Out VALUES (N'fnCalibrationConclusion', N'a line with a Doc', N'none found', N'SKIP');
ELSE
BEGIN
    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        DECLARE @Met INT = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'TestedMetTheStandard'),
                @Signed DATETIME2(0) = '2026-12-01 10:00:00', @FU INT = (SELECT TOP (1) ID FROM dbo.Users ORDER BY ID);
        DELETE FROM dbo.PriorityCalibrationStatusLog WHERE Doc = @FDoc;   /* rolled back */
        /* 1. an unsigned draft verdict is not shown: the status mapping is */
        SET @V = (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(@FOd, @FItem, @FDoc, '37', NULL, @Met));
        /* 2. Priority's log */
        INSERT dbo.PriorityCalibrationStatusLog (Doc, Kline, StatusCode, Conclusion) VALUES (@FDoc, 1, 'GR', '40'),
                                                                                         (@FDoc, 2, 'H1', NULL);
        SET @V = CONCAT(@V, '/', (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(@FOd, @FItem, @FDoc, NULL, NULL, @Met)));
        /* 3. no app AC (MABA 2000 owns it): Priority's log wins over a signed verdict saved in the app */
        SET @V = CONCAT(@V, '/', (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(@FOd, @FItem, @FDoc, '45', @Signed, @Met)));
        /* 4. the app owns it: its signed verdict wins */
        INSERT dbo.PriorityStatusOutbox (Doc, StatusCode, EventKey, State, OrderDetailsItemId, EventAt)
        VALUES (@FDoc, 'AC', N'mba1074t:ac', 'ReportOnly', @FItem, SYSDATETIME());
        SET @V = CONCAT(@V, '/', (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(@FOd, @FItem, @FDoc, '45', @Signed, @Met)));
        /* 5. a correction is open: the issued verdict, not the draft one */
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, Status,
                                              OpenedByUserId, BeforeCalibrationConclusion)
        VALUES (@FOd, @FItem, 1, @FU, N'Open', @FU, '99');
        SET @V = CONCAT(@V, '/', (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(@FOd, @FItem, @FDoc, '37', NULL, @Met)));
        /* 6. nothing at all */
        SET @V = CONCAT(@V, '/', (SELECT ISNULL(CalibrationConclusion, '-') FROM dbo.fnCalibrationConclusion(NULL, NULL, NULL, NULL, NULL, NULL)));
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'result: draft hidden, log, MABA 2000 log first, app signed, open correction, none',
           N'99/40/40/45/99/-', ISNULL(@Err, @V), IIF(@Err IS NULL AND @V = N'99/40/40/45/99/-', N'PASS', N'FAIL');
END;

/* The procedures above return result sets of their own; this table is the last one. */
SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
