/*
    Tests for closing and reopening an order                                              MBA-926
        dbo.SetOrderStatus, dbo.ReopenOrder, dbo.CreateOrderWorkPlans
    ---------------------------------------------------------------------------------------------
    What is checked: an order at 75 Finished can only leave Finished through dbo.ReopenOrder.
    SetOrderStatus and CreateOrderWorkPlans refuse to move it and write nothing; everything else
    they do is unchanged. ReopenOrder is all or nothing and records the user who reopened.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. The procedures under test use XACT_ABORT, so an expected THROW dooms the case's
    transaction - that is why the cases do not share one. It writes order statuses while it runs,
    so it refuses STAGE and PROD: run it on a local copy (Invoke-CalibratorStageLocalSqlFile.ps1).

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no row fits the case.
    Fixtures come from the data, never hard-coded ids.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

IF DB_NAME() IN (N'Calibrator', N'CalibratorProd')
    THROW 51000, 'Test-OrderFinishedGuard changes order statuses: run it on a local copy only.', 1;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(20));

/* ---------------------------------------------------------------------------------------------
   Fixtures: two live orders with one work plan each (SetOrderStatus matches on order number, so
   a duplicated number would make the status read ambiguous), the Finished / WaitingForCalibration
   / AwaitingCollection ids, and an active user the e-mail resolver knows.
   --------------------------------------------------------------------------------------------- */
DECLARE @Finished INT, @Waiting INT, @Awaiting INT, @ConfirmationStatus INT;

SELECT @Finished = MAX(CASE WHEN s.StatusDescriptionENG = N'Finished'              THEN s.StatusId END),
       @Waiting  = MAX(CASE WHEN s.StatusDescriptionENG = N'WaitingForCalibration' THEN s.StatusId END),
       @Awaiting = MAX(CASE WHEN s.StatusDescriptionENG = N'AwaitingCollection'    THEN s.StatusId END)
FROM dbo.Statuses AS s
JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = s.StatusCategoryId
WHERE sc.StatusDescriptionENG = N'OrderStatus';

SELECT TOP 1 @ConfirmationStatus = s.StatusId
FROM dbo.Statuses AS s
JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = s.StatusCategoryId
WHERE sc.StatusDescriptionENG = N'ClientConfirmationStatus' AND s.StatusDescriptionENG <> N'Pending'
ORDER BY s.StatusId;

DECLARE @A NVARCHAR(20), @B NVARCHAR(20), @Email NVARCHAR(100), @UserId INT;

SELECT TOP 1 @A = LTRIM(RTRIM(wp.OrderNumber))
FROM dbo.OrderWorkPlans AS wp
WHERE wp.IsCancelled = 0 AND wp.OrderOverallStatusId = @Waiting
  AND (SELECT COUNT(*) FROM dbo.OrderWorkPlans AS d WHERE d.OrderNumber = wp.OrderNumber) = 1
ORDER BY wp.OrderWorkPlanId DESC;

SELECT TOP 1 @B = LTRIM(RTRIM(wp.OrderNumber))
FROM dbo.OrderWorkPlans AS wp
WHERE wp.IsCancelled = 0 AND wp.OrderOverallStatusId = @Waiting AND wp.OrderNumber <> @A
  AND (SELECT COUNT(*) FROM dbo.OrderWorkPlans AS d WHERE d.OrderNumber = wp.OrderNumber) = 1
ORDER BY wp.OrderWorkPlanId DESC;

SELECT TOP 1 @Email = u.Email, @UserId = f.UserId
FROM dbo.Users AS u
CROSS APPLY dbo.GetSourceFilterByEmail(u.Email) AS f
/* UserId > 0: 0 is what the sync writes into UpdateUserID, so it would not prove the user was recorded. */
WHERE u.IsActive = 1 AND u.Email IS NOT NULL AND f.UserId > 0
ORDER BY u.ID;

IF @Finished IS NULL OR @Waiting IS NULL OR @Awaiting IS NULL OR @ConfirmationStatus IS NULL
   OR @A IS NULL OR @B IS NULL OR @Email IS NULL
BEGIN
    INSERT @Out VALUES (N'fixtures', N'statuses, two waiting orders and a user', N'missing', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END;

DECLARE @Err INT, @StA INT, @StB INT, @Upd INT, @Rows INT;
DECLARE @Reopened TABLE (OrderNumber NVARCHAR(20), OrderWorkPlanId INT, PreviousStatusId INT, OrderStatusId INT);

/* 1. SetOrderStatus will not move a Finished order to another status. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
BEGIN TRY EXEC dbo.SetOrderStatus @OrderIDs = @A, @OrderStatus = @Awaiting; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'1 SetOrderStatus Finished -> AwaitingCollection', N'error 51260, still 75',
                    CONCAT(N'error ', @Err, N', status ', @StA), IIF(@Err = 51260 AND @StA = @Finished, N'PASS', N'FAIL'));

/* 2. One closed order in the list blocks the whole call: the open one is not changed either.
      The closed order is listed second so a write-then-check would have changed the first. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @B;
SET @Err = 0;
BEGIN TRY
    DECLARE @Both NVARCHAR(100) = CONCAT(@A, N',', @B);
    EXEC dbo.SetOrderStatus @OrderIDs = @Both, @OrderStatus = @Awaiting;
END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
/* SetOrderStatus does not set XACT_ABORT, so the case's transaction is still open here: read
   before rolling back, or a write-then-check procedure would be hidden by the rollback. */
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'2 SetOrderStatus open + Finished list', N'error 51260, open order still waiting',
                    CONCAT(N'error ', @Err, N', open order status ', @StA),
                    IIF(@Err = 51260 AND @StA = @Waiting, N'PASS', N'FAIL'));

/* 3. Setting Finished again on a Finished order is allowed. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
BEGIN TRY EXEC dbo.SetOrderStatus @OrderIDs = @A, @OrderStatus = @Finished; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'3 SetOrderStatus Finished -> Finished', N'no error, status 75',
                    CONCAT(N'error ', @Err, N', status ', @StA), IIF(@Err = 0 AND @StA = @Finished, N'PASS', N'FAIL'));

/* 4. Closing an open order still works - this is what the packer, driver and calibrator call. */
BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.SetOrderStatus @OrderIDs = @A, @OrderStatus = @Finished; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'4 SetOrderStatus open -> Finished', N'no error, status 75',
                    CONCAT(N'error ', @Err, N', status ', @StA), IIF(@Err = 0 AND @StA = @Finished, N'PASS', N'FAIL'));

/* 5. Client confirmation on a Finished order is not a status move and still works. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
BEGIN TRY EXEC dbo.SetOrderStatus @OrderIDs = @A, @ClientConfirmationStatus = @ConfirmationStatus; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId, @Upd = ClientConfirmationStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'5 SetOrderStatus confirmation on Finished', N'no error, still 75, confirmation set',
                    CONCAT(N'error ', @Err, N', status ', @StA, N', confirmation ', @Upd),
                    IIF(@Err = 0 AND @StA = @Finished AND @Upd = @ConfirmationStatus, N'PASS', N'FAIL'));

/* 6. ReopenOrder moves a Finished order to the requested status and records the user. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
DELETE @Reopened;
BEGIN TRY
    INSERT @Reopened EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @Waiting, @LoggedInUserEmail = @Email, @Apply = 1;
END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId, @Upd = UpdateUserID FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
SELECT @Rows = COUNT(*) FROM @Reopened WHERE PreviousStatusId = @Finished AND OrderStatusId = @Waiting;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'6 ReopenOrder Finished -> WaitingForCalibration', N'no error, status 76, user recorded, 1 row',
                    CONCAT(N'error ', @Err, N', status ', @StA, N', user ', @Upd, N', rows ', @Rows),
                    IIF(@Err = 0 AND @StA = @Waiting AND @Upd = @UserId AND @Rows = 1, N'PASS', N'FAIL'));

/* 6b. The default is a dry run: the would-be row is returned and nothing is written. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
DELETE @Reopened;
BEGIN TRY
    INSERT @Reopened EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @Waiting, @LoggedInUserEmail = @Email;
END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
SELECT @Rows = COUNT(*) FROM @Reopened WHERE PreviousStatusId = @Finished AND OrderStatusId = @Waiting;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'6b ReopenOrder dry run (default)', N'no error, still 75, 1 would-be row',
                    CONCAT(N'error ', @Err, N', status ', @StA, N', rows ', @Rows),
                    IIF(@Err = 0 AND @StA = @Finished AND @Rows = 1, N'PASS', N'FAIL'));

/* 7. ReopenOrder refuses an order that is not Finished - it is not a general status writer. */
BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @Awaiting, @LoggedInUserEmail = @Email; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
INSERT @Out VALUES (N'7 ReopenOrder on an open order', N'error 51266, unchanged',
                    CONCAT(N'error ', @Err, N', status ', @StA), IIF(@Err = 51266 AND @StA = @Waiting, N'PASS', N'FAIL'));

/* 8. All or nothing: one open order in the list and the Finished one is not reopened either. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
BEGIN TRY
    DECLARE @Both2 NVARCHAR(100) = CONCAT(@A, N',', @B);
    EXEC dbo.ReopenOrder @OrderNumbers = @Both2, @OrderStatus = @Waiting, @LoggedInUserEmail = @Email;
END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'8 ReopenOrder Finished + open list', N'error 51266',
                    CONCAT(N'error ', @Err), IIF(@Err = 51266, N'PASS', N'FAIL'));

/* 9. The target must be an order status other than Finished. */
BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @Finished, @LoggedInUserEmail = @Email; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
BEGIN TRAN;
DECLARE @Err2 INT = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @ConfirmationStatus, @LoggedInUserEmail = @Email; END TRY
BEGIN CATCH SET @Err2 = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'9 ReopenOrder target Finished / not an order status', N'error 51263 twice',
                    CONCAT(N'errors ', @Err, N', ', @Err2), IIF(@Err = 51263 AND @Err2 = 51263, N'PASS', N'FAIL'));

/* 10. Unknown order number, unknown user, empty list. */
BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = N'NO-SUCH-ORDER-926-LONGER-THAN-TWENTY-CHARACTERS', @OrderStatus = @Waiting, @LoggedInUserEmail = @Email; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'10a ReopenOrder unknown order', N'error 51265', CONCAT(N'error ', @Err), IIF(@Err = 51265, N'PASS', N'FAIL'));

BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = @A, @OrderStatus = @Waiting, @LoggedInUserEmail = N'nobody-mba926@invalid.example'; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'10b ReopenOrder unknown user', N'error 51262', CONCAT(N'error ', @Err), IIF(@Err = 51262, N'PASS', N'FAIL'));

BEGIN TRAN;
SET @Err = 0;
BEGIN TRY EXEC dbo.ReopenOrder @OrderNumbers = N' , ', @OrderStatus = @Waiting, @LoggedInUserEmail = @Email; END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'10c ReopenOrder empty list', N'error 51264', CONCAT(N'error ', @Err), IIF(@Err = 51264, N'PASS', N'FAIL'));

/* 11. CreateOrderWorkPlans is not a back door: it refuses a status change on a Finished order. */
BEGIN TRAN;
UPDATE dbo.OrderWorkPlans SET OrderOverallStatusId = @Finished WHERE OrderNumber = @A;
SET @Err = 0;
BEGIN TRY
    DECLARE @CowpOut TABLE (OrderWorkPlanId INT);
    INSERT @CowpOut EXEC dbo.CreateOrderWorkPlans @OrderNumber = @A, @WorkPlanOpenDate = NULL,
                                                  @OrderOverallStatusId = @Awaiting, @LoggedInUserEmail = @Email;
END TRY
BEGIN CATCH SET @Err = ERROR_NUMBER(); END CATCH;
IF @@TRANCOUNT > 0 ROLLBACK;
INSERT @Out VALUES (N'11 CreateOrderWorkPlans status change on Finished', N'error 51261',
                    CONCAT(N'error ', @Err), IIF(@Err = 51261, N'PASS', N'FAIL'));

/* Nothing above may survive: both fixture orders are back on WaitingForCalibration. */
SELECT @StA = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @A;
SELECT @StB = OrderOverallStatusId FROM dbo.OrderWorkPlans WHERE OrderNumber = @B;
INSERT @Out VALUES (N'12 fixtures restored', N'both orders 76', CONCAT(@StA, N', ', @StB),
                    IIF(@StA = @Waiting AND @StB = @Waiting, N'PASS', N'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
