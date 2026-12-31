/*
    Tests for the report approver and the second-signature authorization                    MBA-1005
    ---------------------------------------------------------------------------------------------
    dbo.Users.CanApproveReports, dbo.OrderDetailsItems.ReportApproverId, and the procedures that
    carry them: dbo.AssignProductIdentificationData (0 clears Calibrator 2 / the approver),
    dbo.GetOrderDetailsDevices (ReportApproverId, RequiresSecondPersonSignature),
    dbo.SetReportDisplayOptions (the approver, not Calibrator 2, may not change "% of Spec"), the
    approver checks in AssignProductIdentificationData (authorization, second person, signed report),
    OrderDetailsItems.ReportPageSettings (saved and read back; not JSON is refused),
    dbo.EditUserRecord (@CanApproveReports, callable without @WelcomeEmailSentDate).

    Run against a database where the two columns and the procedures are deployed. Anything other
    than 'PASS' in Result is a failure, except 'SKIP', which says why. Every write is rolled back.
    Each refusal runs in a transaction of its own (XACT_ABORT ON dooms the one it happens in).

    The procedures under test return result sets of their own, so read the LAST one. Run with
    `sqlcmd -I -f 65001 -i Test-ReportApprover.sql` (-I: the procedures need QUOTED_IDENTIFIER ON).
    A runner that keeps only one result set per batch shows the wrong one.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(120), Actual NVARCHAR(300),
                    Result NVARCHAR(10));

/* two active calibrators whose e-mail no other user shares (procedures look users up by it) */
DECLARE @CalibA NVARCHAR(255), @IdA INT, @CalibB NVARCHAR(255), @IdB INT;
SELECT TOP (1) @CalibA = u.Email, @IdA = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'Calibrator' AND u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;
SELECT TOP (1) @CalibB = u.Email, @IdB = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'Calibrator' AND u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > @IdA
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

/* a live, unsigned line */
DECLARE @Od INT, @Item INT, @Pct BIT;
SELECT TOP (1) @Od = i.OrderDetailId, @Item = i.OrderDetailsItemId, @Pct = ISNULL(i.ShouldShowPercentOfSpec, 0)
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.RemarksLockedDate IS NULL
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @Err NVARCHAR(400), @V NVARCHAR(300);

INSERT @Out SELECT N'two calibrators and a test line were found', N'all found',
       CONCAT('A=', @IdA, ' B=', @IdB, ' line=', @Od, '/', @Item),
       CASE WHEN @IdA IS NOT NULL AND @IdB IS NOT NULL AND @Item IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

/* ---- the columns ------------------------------------------------------------------------------ */
SELECT @V = CONCAT(TYPE_NAME(c.user_type_id), ' nullable=', c.is_nullable, ' default=', dc.definition)
FROM sys.columns AS c
LEFT JOIN sys.default_constraints AS dc ON dc.parent_object_id = c.object_id AND dc.parent_column_id = c.column_id
WHERE c.object_id = OBJECT_ID('dbo.Users') AND c.name = 'CanApproveReports';
INSERT @Out SELECT N'Users.CanApproveReports is bit, not null, default 0', N'bit nullable=0 default=((0))', @V,
       IIF(@V = N'bit nullable=0 default=((0))', N'PASS', N'FAIL');

SELECT @V = CONCAT(TYPE_NAME(c.user_type_id), ' nullable=', c.is_nullable)
FROM sys.columns AS c WHERE c.object_id = OBJECT_ID('dbo.OrderDetailsItems') AND c.name = 'ReportApproverId';
INSERT @Out SELECT N'OrderDetailsItems.ReportApproverId is a nullable int', N'int nullable=1', @V,
       IIF(@V = N'int nullable=1', N'PASS', N'FAIL');

SELECT @V = CONCAT(TYPE_NAME(c.user_type_id), '(', c.max_length / 2, ') nullable=', c.is_nullable)
FROM sys.columns AS c WHERE c.object_id = OBJECT_ID('dbo.OrderDetailsItems') AND c.name = 'ReportPageSettings';
INSERT @Out SELECT N'OrderDetailsItems.ReportPageSettings is a nullable nvarchar(1000)', N'nvarchar(1000) nullable=1', @V,
       IIF(@V = N'nvarchar(1000) nullable=1', N'PASS', N'FAIL');

/* ---- the read procedure ----------------------------------------------------------------------- */
SELECT @V = STRING_AGG(CONCAT(name, ':', system_type_name), ', ') WITHIN GROUP (ORDER BY name)
FROM sys.dm_exec_describe_first_result_set(N'EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = 1', NULL, 0)
WHERE name IN ('ReportApproverId', 'RequiresSecondPersonSignature', 'ReportPageSettings');
INSERT @Out SELECT N'GetOrderDetailsDevices returns the approver, the instruction and the page settings',
       N'ReportApproverId:int, ReportPageSettings:nvarchar(1000), RequiresSecondPersonSignature:bit', @V,
       IIF(@V = N'ReportApproverId:int, ReportPageSettings:nvarchar(1000), RequiresSecondPersonSignature:bit', N'PASS', N'FAIL');

IF @IdA IS NOT NULL AND @IdB IS NOT NULL AND @Item IS NOT NULL
BEGIN
    /* ---- AssignProductIdentificationData: set, keep, clear -------------------------------------- */
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Users SET CanApproveReports = 1 WHERE ID = @IdB;   /* rolled back */
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @MainCalibratorId = @IdA, @SecondCalibratorId = @IdB, @ReportApproverId = @IdB;
        SELECT @V = CONCAT(MainCalibratorId, '/', SecondCalibratorId, '/', ReportApproverId)
        FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT @Out SELECT N'ids set Calibrator 1, Calibrator 2 and the approver', CONCAT(@IdA, '/', @IdB, '/', @IdB), @V,
               IIF(@V = CONCAT(@IdA, '/', @IdB, '/', @IdB), N'PASS', N'FAIL');

        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @VisualCheck = N'MBA-1005 test';
        SELECT @V = CONCAT(MainCalibratorId, '/', SecondCalibratorId, '/', ReportApproverId)
        FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT @Out SELECT N'NULL leaves Calibrator 2 and the approver', CONCAT(@IdA, '/', @IdB, '/', @IdB), @V,
               IIF(@V = CONCAT(@IdA, '/', @IdB, '/', @IdB), N'PASS', N'FAIL');

        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @SecondCalibratorId = 0, @ReportApproverId = 0;
        SELECT @V = CONCAT(MainCalibratorId, '/', ISNULL(CAST(SecondCalibratorId AS NVARCHAR(20)), 'null'), '/',
                           ISNULL(CAST(ReportApproverId AS NVARCHAR(20)), 'null'))
        FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT @Out SELECT N'0 clears Calibrator 2 and the approver, keeps Calibrator 1', CONCAT(@IdA, '/null/null'), @V,
               IIF(@V = CONCAT(@IdA, '/null/null'), N'PASS', N'FAIL');
    ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'AssignProductIdentificationData round trip', N'no error', ERROR_MESSAGE(), N'FAIL';
    END CATCH;

    /* ---- AssignProductIdentificationData: the page settings ------------------------------------ */
    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'{"showDrawing":false,"conclusionType":"K=2"}';
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @VisualCheck = N'MBA-1005 test';
        SELECT @V = ReportPageSettings FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'page settings are saved, and NULL leaves them', N'{"showDrawing":false,"conclusionType":"K=2"}',
           COALESCE(@Err, @V), IIF(@Err IS NULL AND @V = N'{"showDrawing":false,"conclusionType":"K=2"}', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'not json';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'page settings that are not JSON are refused', N'ReportPageSettings must be a JSON object.',
           ISNULL(@Err, N'(no error)'), IIF(@Err = N'ReportPageSettings must be a JSON object.', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'[1, 2]';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'page settings that are a JSON array are refused', N'ReportPageSettings must be a JSON object.',
           ISNULL(@Err, N'(no error)'), IIF(@Err = N'ReportPageSettings must be a JSON object.', N'PASS', N'FAIL');

    /* the approver may not change Calibrator 1's choices, but re-sending them is fine */
    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET MainCalibratorId = @IdA, ReportApproverId = @IdB, RemarksLockedDate = NULL,
                                         ReportPageSettings = N'{"showDrawing":false}'
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibB, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'{"showDrawing":false}';
        SET @V = N'same accepted';
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibB, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'{"showDrawing":true}';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'the approver re-sends the page settings but may not change them',
           N'same accepted / The report approver cannot change the report options.', CONCAT(@V, ' / ', @Err),
           IIF(@V = N'same accepted' AND @Err = N'The report approver cannot change the report options.', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET MainCalibratorId = @IdA, ReportApproverId = @IdA, RemarksLockedDate = SYSUTCDATETIME(),
                                         ReportPageSettings = N'{"showDrawing":false}'
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportPageSettings = N'{"showDrawing":true}';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'page settings of a signed report cannot change', N'The report is signed; its options ...',
           ISNULL(@Err, N'(no error)'), IIF(@Err = N'The report is signed; its options can no longer change.', N'PASS', N'FAIL');

    /* ---- AssignProductIdentificationData: the approver checks (review of PR #100) --------------- */
    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Users SET CanApproveReports = 0 WHERE ID = @IdB;
        UPDATE dbo.OrderDetailsItems SET ReportApproverId = NULL WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportApproverId = @IdB;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'an approver without the authorization is refused', N'The report approver must be an active user ...',
           ISNULL(@Err, N'(no error)'),
           IIF(@Err = N'The report approver must be an active user with the second-signature authorization.', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Users SET CanApproveReports = 0 WHERE ID = @IdB;
        UPDATE dbo.OrderDetailsItems SET ReportApproverId = @IdB WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportApproverId = @IdB, @VisualCheck = N'MBA-1005 test';
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N're-sending the stored approver is not refused (backfilled lines)', N'(no error)',
           ISNULL(@Err, N'(no error)'), IIF(@Err IS NULL, N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Users SET CanApproveReports = 1 WHERE ID = @IdA;
        UPDATE c SET SignatureAmount = 2
        FROM dbo.Customers AS c
        JOIN dbo.OrderWorkPlans AS wp ON wp.CustomerId = c.CustomerId
        JOIN dbo.OrderDetails AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId
        WHERE od.OrderDetailId = @Od;
        UPDATE dbo.OrderDetailsItems SET ReportApproverId = NULL WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @MainCalibratorId = @IdA, @ReportApproverId = @IdA;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'Calibrator 1 approving is refused when the customer requires a second person',
           N'This customer requires a second person ...', ISNULL(@Err, N'(no error)'),
           IIF(@Err = N'This customer requires a second person to approve the report.', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.Users SET CanApproveReports = 1 WHERE ID IN (@IdA, @IdB);
        UPDATE dbo.OrderDetailsItems SET ReportApproverId = @IdA, RemarksLockedDate = SYSUTCDATETIME()
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        EXEC dbo.AssignProductIdentificationData @UserEmail = @CalibA, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
             @ReportApproverId = @IdB;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'the approver of a signed report cannot change', N'The report is signed; its approver ...',
           ISNULL(@Err, N'(no error)'),
           IIF(@Err = N'The report is signed; its approver can no longer change.', N'PASS', N'FAIL');

    /* ---- SetReportDisplayOptions: the approver may not change "% of Spec" ---------------------- */
    DECLARE @NewPct BIT = IIF(@Pct = 1, 0, 1);
    DROP TABLE IF EXISTS #R;
    CREATE TABLE #R (OrderDetailId INT, OrderDetailsItemId INT, ShouldShowPercentOfSpec BIT,
                     BillingCycles INT, Outcome NVARCHAR(10));

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET MainCalibratorId = @IdA, SecondCalibratorId = NULL, ReportApproverId = @IdB
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT #R EXEC dbo.SetReportDisplayOptions @CalibB, @Od, @Item, @NewPct;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'the approver is refused a "% of Spec" change', N'The report approver cannot change the report options.',
           ISNULL(@Err, N'(no error)'), IIF(@Err = N'The report approver cannot change the report options.', N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET MainCalibratorId = @IdA, SecondCalibratorId = @IdB, ReportApproverId = @IdA
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        DELETE #R;
        INSERT #R EXEC dbo.SetReportDisplayOptions @CalibB, @Od, @Item, @NewPct;
        SELECT @V = Outcome FROM #R;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'Calibrator 2 (trainee) of a line with an approver is not refused', N'Updated', ISNULL(@Err, @V),
           IIF(@Err IS NULL AND @V = N'Updated', N'PASS', N'FAIL');

    SET @Err = NULL; SET @V = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET MainCalibratorId = @IdA, SecondCalibratorId = @IdB, ReportApproverId = NULL
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        DELETE #R;
        INSERT #R EXEC dbo.SetReportDisplayOptions @CalibB, @Od, @Item, @NewPct;
        SELECT @V = Outcome FROM #R;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'Calibrator 2 (trainee) of a line with no approver is not refused', N'Updated',
           ISNULL(@Err, @V), IIF(@Err IS NULL AND @V = N'Updated', N'PASS', N'FAIL');

    /* ---- EditUserRecord: the flag, without @WelcomeEmailSentDate -------------------------------- */
    SET @Err = NULL;
    BEGIN TRY
    BEGIN TRANSACTION;
        EXEC dbo.EditUserRecord @LoggedInUserEmail = @CalibA, @UserId = @IdB, @CanApproveReports = 1;
        SELECT @V = CONCAT(CanApproveReports, '') FROM dbo.Users WHERE ID = @IdB;
        EXEC dbo.EditUserRecord @LoggedInUserEmail = @CalibA, @UserId = @IdB, @FirstName = NULL;
        SELECT @V = CONCAT(@V, '/', CanApproveReports) FROM dbo.Users WHERE ID = @IdB;
        EXEC dbo.EditUserRecord @LoggedInUserEmail = @CalibA, @UserId = @IdB, @CanApproveReports = 0;
        SELECT @V = CONCAT(@V, '/', CanApproveReports) FROM dbo.Users WHERE ID = @IdB;
    ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'EditUserRecord grants, keeps on NULL, revokes', N'1/1/0', ISNULL(@Err, @V),
           IIF(@Err IS NULL AND @V = N'1/1/0', N'PASS', N'FAIL');
END;

/* The procedures above return result sets of their own; this table is the last one. */
SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
