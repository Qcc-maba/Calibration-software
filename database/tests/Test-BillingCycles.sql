/*
    Tests for the chamber line's billing cycle count                                         MBA-984
    ---------------------------------------------------------------------------------------------
    dbo.OrderDetailsItems.BillingCycles, the @BillingCycles / @ShouldResetBillingCycles parameters
    of dbo.SetReportDisplayOptions, and the column in dbo.GetOrderDetailsDevices' result.

    Rules under test (Nofar 38607): only TeamLeader (the Department Head role) and SuperAdmin may
    change it; it stays editable after the report is signed; it never touches "% of Spec".

    Run against a database where the column and both procedures are deployed. Anything other than
    'PASS' in Result is a failure, except 'SKIP', which only appears when the database has no user
    of the role a case needs, and says so. Every write happens inside a transaction that is rolled
    back. Each refusal runs in a transaction of its own, because the procedure runs with
    XACT_ABORT ON and an error dooms the transaction it happens in.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(100), Actual NVARCHAR(200),
                    Result NVARCHAR(10));

DROP TABLE IF EXISTS #R;
CREATE TABLE #R (OrderDetailId INT, OrderDetailsItemId INT, ShouldShowPercentOfSpec BIT,
                 BillingCycles INT, Outcome NVARCHAR(10));

/* one active user of a role, whose e-mail no other user shares (the procedure looks users up by it) */
DECLARE @Head NVARCHAR(255), @HeadId INT, @Admin NVARCHAR(255), @Calib NVARCHAR(255), @CalibId INT;
SELECT TOP (1) @Head = u.Email, @HeadId = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'TeamLeader' AND u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;
SELECT TOP (1) @Admin = u.Email
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'SuperAdmin' AND u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;
SELECT TOP (1) @Calib = u.Email, @CalibId = u.ID
FROM dbo.Users AS u JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName = N'Calibrator' AND u.IsActive = 1 AND u.Email IS NOT NULL AND u.ID > 0
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS d WHERE d.Email = u.Email AND d.ID <> u.ID)
ORDER BY u.ID;

/* a live, unsigned line with no billing value, not tied to the test users' calibrator slots */
DECLARE @Od INT, @Item INT, @Pct BIT;
SELECT TOP (1) @Od = i.OrderDetailId, @Item = i.OrderDetailsItemId, @Pct = i.ShouldShowPercentOfSpec
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.BillingCycles IS NULL AND i.RemarksLockedDate IS NULL
  AND i.MainCalibratorId IS NULL AND i.SecondCalibratorId IS NULL
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @Err NVARCHAR(400), @V NVARCHAR(200);

INSERT @Out SELECT N'a department head and a test line were found', N'both found',
       CONCAT('head=', @HeadId, ' line=', @Od, '/', @Item),
       CASE WHEN @Head IS NOT NULL AND @Item IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

/* ---- the column -------------------------------------------------------------------------------- */
SELECT @V = CONCAT(TYPE_NAME(c.user_type_id), ' nullable=', c.is_nullable, ' check=', cc.definition)
FROM sys.columns AS c
LEFT JOIN sys.check_constraints AS cc ON cc.parent_object_id = c.object_id AND cc.parent_column_id = c.column_id
WHERE c.object_id = OBJECT_ID('dbo.OrderDetailsItems') AND c.name = 'BillingCycles';
INSERT @Out SELECT N'column is a nullable int, 0 to 1000', N'int nullable=1 check=([BillingCycles]>=(0) AND [BillingCycles]<=(1000))', @V,
       CASE WHEN @V = N'int nullable=1 check=([BillingCycles]>=(0) AND [BillingCycles]<=(1000))' THEN N'PASS' ELSE N'FAIL' END;

INSERT @Out SELECT N'no line has a value before anyone sets one', N'0',
       (SELECT CAST(COUNT(*) AS NVARCHAR(20)) FROM dbo.OrderDetailsItems WHERE BillingCycles IS NOT NULL),
       CASE WHEN NOT EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE BillingCycles IS NOT NULL)
            THEN N'PASS' ELSE N'SKIP' END;   /* SKIP once real values exist: then it says nothing */

/* ---- the read procedure returns it, nullable --------------------------------------------------- */
SELECT @V = MAX(CONCAT(name, ':', system_type_name, ' nullable=', CAST(is_nullable AS INT)))
FROM sys.dm_exec_describe_first_result_set(N'EXEC dbo.GetOrderDetailsDevices @OrderWorkPlanId = 1', NULL, 0)
WHERE name = 'BillingCycles';
INSERT @Out SELECT N'GetOrderDetailsDevices returns it as a nullable int', N'BillingCycles:int nullable=1', @V,
       CASE WHEN @V = N'BillingCycles:int nullable=1' THEN N'PASS' ELSE N'FAIL' END;

IF @Head IS NOT NULL AND @Item IS NOT NULL
BEGIN
    /* ---- department head: writes, rolled back ----------------------------------------------- */
    /* TRY/CATCH so an unexpected error (wrong deploy order, a refusal) still ends in the PASS/FAIL
       table, with the step that failed, instead of a bare error */
    DECLARE @Updated DATETIME;
    BEGIN TRY
    BEGIN TRANSACTION;

        SELECT @Updated = UpdatedDate FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 5;
        INSERT @Out SELECT N'department head sets 5', N'5 Updated', CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 5 AND Outcome = N'Updated'
                     AND (SELECT BillingCycles FROM dbo.OrderDetailsItems
                          WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item) = 5
                    THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT @Out SELECT N'"% of Spec" untouched by a billing change', CONCAT(@Pct, ''),
               (SELECT CONCAT(ShouldShowPercentOfSpec, '') FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item),
               IIF((SELECT ShouldShowPercentOfSpec FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item) = @Pct,
                   N'PASS', N'FAIL');

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 5;
        INSERT @Out SELECT N'setting 5 again is idempotent', N'5 NoChange', CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 5 AND Outcome = N'NoChange' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, NULL;
        INSERT @Out SELECT N'NULL keeps the stored value', N'5 NoChange', CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 5 AND Outcome = N'NoChange' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 0;
        INSERT @Out SELECT N'0 is allowed', N'0 Updated', CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 0 AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, NULL, 1;
        INSERT @Out SELECT N'reset goes back to "same as the report"', N'NULL Updated',
               CONCAT(ISNULL(CAST(BillingCycles AS NVARCHAR(10)), N'NULL'), ' ', Outcome),
               CASE WHEN BillingCycles IS NULL AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, NULL, 1;
        INSERT @Out SELECT N'reset again is idempotent', N'NULL NoChange',
               CONCAT(ISNULL(CAST(BillingCycles AS NVARCHAR(10)), N'NULL'), ' ', Outcome),
               CASE WHEN BillingCycles IS NULL AND Outcome = N'NoChange' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        INSERT @Out SELECT N'UpdatedDate untouched (sync health check reads it)', N'same',
               IIF(EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item
                           AND (UpdatedDate = @Updated OR (UpdatedDate IS NULL AND @Updated IS NULL))), N'same', N'changed'),
               IIF(EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item
                           AND (UpdatedDate = @Updated OR (UpdatedDate IS NULL AND @Updated IS NULL))), N'PASS', N'FAIL');

        /* signed report: billing stays editable (Nofar 38607) */
        UPDATE dbo.OrderDetailsItems SET RemarksLockedDate = SYSUTCDATETIME()
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 3;
        INSERT @Out SELECT N'signed report: department head can still change it', N'3 Updated',
               CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 3 AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

        /* the department head is the line's second calibrator: billing is not a report option */
        UPDATE dbo.OrderDetailsItems SET RemarksLockedDate = NULL, MainCalibratorId = NULL, SecondCalibratorId = @HeadId
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 4;
        INSERT @Out SELECT N'second calibrator who is department head can change it', N'4 Updated',
               CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 4 AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;

    ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        DELETE #R;
        INSERT @Out SELECT N'department head block ran without an error', N'no error',
               CONCAT('after "', (SELECT TOP (1) Test FROM @Out ORDER BY Seq DESC), '": ', @Err), N'FAIL';
    END CATCH;

    /* ---- super admin ------------------------------------------------------------------------- */
    IF @Admin IS NULL
        INSERT @Out SELECT N'super admin can change it', N'7 Updated', N'no active SuperAdmin on this database', N'SKIP';
    ELSE
    BEGIN
        BEGIN TRANSACTION;
            INSERT #R EXEC dbo.SetReportDisplayOptions @Admin, @Od, @Item, NULL, 7;
            INSERT @Out SELECT N'super admin can change it', N'7 Updated', CONCAT(BillingCycles, ' ', Outcome),
                   CASE WHEN BillingCycles = 7 AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
            FROM #R;
            DELETE #R;
        ROLLBACK TRANSACTION;
    END;

    /* ---- calibrator ---------------------------------------------------------------------------- */
    IF @Calib IS NULL
    BEGIN
        INSERT @Out SELECT N'calibrator is refused', N'Only a department head ...', N'no active Calibrator on this database', N'SKIP';
        INSERT @Out SELECT N'calibrator re-sending the stored value is accepted', N'6 NoChange', N'no active Calibrator', N'SKIP';
    END
    ELSE
    BEGIN
        SET @Err = NULL;
        BEGIN TRY
            BEGIN TRANSACTION;
            INSERT #R EXEC dbo.SetReportDisplayOptions @Calib, @Od, @Item, NULL, 2;
            ROLLBACK TRANSACTION;
        END TRY
        BEGIN CATCH
            SET @Err = ERROR_MESSAGE();
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END CATCH;
        INSERT @Out SELECT N'calibrator is refused', N'Only a department head ...', @Err,
               CASE WHEN @Err = N'Only a department head can change the billing cycles.' THEN N'PASS' ELSE N'FAIL' END;

        SET @Err = NULL;
        BEGIN TRY
            BEGIN TRANSACTION;
            INSERT #R EXEC dbo.SetReportDisplayOptions @Calib, @Od, @Item, NULL, NULL, 1;
            INSERT @Out SELECT N'calibrator: reset of an unset value is NoChange', N'NULL NoChange',
                   CONCAT(ISNULL(CAST(BillingCycles AS NVARCHAR(10)), N'NULL'), ' ', Outcome),
                   CASE WHEN BillingCycles IS NULL AND Outcome = N'NoChange' THEN N'PASS' ELSE N'FAIL' END
            FROM #R;
            DELETE #R;

            UPDATE dbo.OrderDetailsItems SET BillingCycles = 6 WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
            INSERT #R EXEC dbo.SetReportDisplayOptions @Calib, @Od, @Item, NULL, 6;
            INSERT @Out SELECT N'calibrator re-sending the stored value is accepted', N'6 NoChange',
                   CONCAT(BillingCycles, ' ', Outcome),
                   CASE WHEN BillingCycles = 6 AND Outcome = N'NoChange' THEN N'PASS' ELSE N'FAIL' END
            FROM #R;
            DELETE #R;
            ROLLBACK TRANSACTION;
        END TRY
        BEGIN CATCH
            SET @Err = ERROR_MESSAGE();
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            INSERT @Out SELECT N'calibrator re-sending the stored value is accepted', N'no error', @Err, N'FAIL';
        END CATCH;

        SET @Err = NULL;
        BEGIN TRY
            BEGIN TRANSACTION;
            UPDATE dbo.OrderDetailsItems SET BillingCycles = 6 WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
            INSERT #R EXEC dbo.SetReportDisplayOptions @Calib, @Od, @Item, NULL, NULL, 1;
            ROLLBACK TRANSACTION;
        END TRY
        BEGIN CATCH
            SET @Err = ERROR_MESSAGE();
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        END CATCH;
        INSERT @Out SELECT N'calibrator reset of a set value is refused', N'Only a department head ...', @Err,
               CASE WHEN @Err = N'Only a department head can change the billing cycles.' THEN N'PASS' ELSE N'FAIL' END;
    END;

    /* ---- bad input -------------------------------------------------------------------------------- */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRANSACTION;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, -1;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    END CATCH;
    INSERT @Out SELECT N'a negative count is refused', N'The billing cycles cannot be negative.', @Err,
           CASE WHEN @Err = N'The billing cycles cannot be negative.' THEN N'PASS' ELSE N'FAIL' END;

    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRANSACTION;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 1001;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    END CATCH;
    INSERT @Out SELECT N'more than 1000 is refused', N'The billing cycles cannot be more than 1000.', @Err,
           CASE WHEN @Err = N'The billing cycles cannot be more than 1000.' THEN N'PASS' ELSE N'FAIL' END;

    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRANSACTION;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 1000;
        INSERT @Out SELECT N'1000 itself is accepted', N'1000 Updated', CONCAT(BillingCycles, ' ', Outcome),
               CASE WHEN BillingCycles = 1000 AND Outcome = N'Updated' THEN N'PASS' ELSE N'FAIL' END
        FROM #R;
        DELETE #R;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        DELETE #R;
        INSERT @Out SELECT N'1000 itself is accepted', N'1000 Updated', @Err, N'FAIL';
    END CATCH;

    /* the CHECK alone, past the procedure: a direct write of 1001 is refused by the column */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRANSACTION;
        UPDATE dbo.OrderDetailsItems SET BillingCycles = 1001 WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    END CATCH;
    INSERT @Out SELECT N'the column itself refuses 1001', N'CHECK constraint conflict', LEFT(@Err, 120),
           CASE WHEN @Err LIKE N'%CK_OrderDetailsItems_BillingCycles%' THEN N'PASS' ELSE N'FAIL' END;

    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRANSACTION;
        INSERT #R EXEC dbo.SetReportDisplayOptions @Head, @Od, @Item, NULL, 5, 1;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    END CATCH;
    INSERT @Out SELECT N'a count and a reset together are refused', N'Give either ...', @Err,
           CASE WHEN @Err = N'Give either a billing cycle count or a reset, not both.' THEN N'PASS' ELSE N'FAIL' END;

    /* ---- nothing left behind ---------------------------------------------------------------------- */
    INSERT @Out SELECT N'rolled back: the test line is as it was', N'NULL, unsigned, no calibrators',
           (SELECT CONCAT(ISNULL(CAST(BillingCycles AS NVARCHAR(10)), N'NULL'), ', ',
                          IIF(RemarksLockedDate IS NULL, 'unsigned', 'signed'), ', ',
                          IIF(MainCalibratorId IS NULL AND SecondCalibratorId IS NULL, 'no calibrators', 'calibrators set'))
            FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item),
           CASE WHEN EXISTS (SELECT 1 FROM dbo.OrderDetailsItems WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item
                             AND BillingCycles IS NULL AND RemarksLockedDate IS NULL AND IsDeleted = 0
                             AND MainCalibratorId IS NULL AND SecondCalibratorId IS NULL)
                THEN N'PASS' ELSE N'FAIL' END;
END;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
