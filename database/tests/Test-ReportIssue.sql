/*
    Test-ReportIssue.sql                                                                MBA-1030
    ---------------------------------------------------------------------------------------------
    dbo.IssueReportRevision (part 3: issuing an updated report), dbo.GetReportRevision by id, and
    dbo.GetCustomerCalibrationReports serving the latest issued version.

    Every case runs in its own transaction and is rolled back. Fixtures are picked from the data:
    a report with an MBA number and an active main calibrator, another active staff member as the
    approver, and (for section 4) a portal contact of the report's customer.

    Run with sqlcmd -I (or any client with QUOTED_IDENTIFIER ON).
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(100),
                    Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(80));

DROP TABLE IF EXISTS #I;
CREATE TABLE #I (revisionId INT, status NVARCHAR(20), isIssued BIT, isWaitingForApprover BIT, requestStatus NVARCHAR(20));
DROP TABLE IF EXISTS #Rev;
CREATE TABLE #Rev (id INT, orderDetailId INT, orderDetailsItemId INT, updateLevel INT, status NVARCHAR(20),
                   baseReportNumber NVARCHAR(100), reportNumber NVARCHAR(110), reason NVARCHAR(1000),
                   updateCause NVARCHAR(20), calibratorId INT, calibratorName NVARCHAR(400),
                   customerPortalRequestId BIGINT, calibrationDate DATETIME2(0), openedDate DATETIME2(3),
                   lastIssuedLevel INT);

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Item INT, @Od INT, @Cust INT, @Base NVARCHAR(100), @Order NVARCHAR(100), @MainId INT, @MainEmail NVARCHAR(100);
SELECT TOP (1) @Item = it.OrderDetailsItemId, @Od = it.OrderDetailId, @Cust = wp.CustomerId,
       @Base = NULLIF(it.MbaReportNumber, N''), @Order = wp.OrderNumber,
       @MainId = u.ID, @MainEmail = LOWER(LTRIM(RTRIM(u.Email)))
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId = it.OrderDetailId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId AND wp.IsCancelled = 0
INNER JOIN dbo.Users          AS u  ON u.ID = it.MainCalibratorId AND u.IsActive = 1 AND u.Email LIKE N'%_@_%'
INNER JOIN dbo.UserRoles      AS ur ON ur.UserRoleId = u.UserRoleId AND ur.UserRoleName <> N'Customer'
WHERE ISNULL(it.IsDeleted, 0) = 0 AND ISNULL(it.IsCancelled, 0) = 0
  AND NULLIF(it.MbaReportNumber, N'') IS NOT NULL AND it.MbaReportNumber LIKE N'%/%'
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv WHERE rv.OrderDetailsItemId = it.OrderDetailsItemId)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportFile AS f WHERE f.OrderDetailsItemId = it.OrderDetailsItemId)
  /* section 4 needs a portal contact of the customer; prefer such a report */
ORDER BY IIF(EXISTS (SELECT 1 FROM dbo.CustomerContacts AS cc
                     WHERE cc.CustomerId = wp.CustomerId AND cc.CustomerContactEmail LIKE N'%_@_%'), 0, 1),
         it.OrderDetailsItemId DESC;

DECLARE @ApproverId INT, @ApproverEmail NVARCHAR(100);
SELECT TOP (1) @ApproverId = u.ID, @ApproverEmail = LOWER(LTRIM(RTRIM(u.Email)))
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND ur.UserRoleName <> N'Customer' AND u.Email LIKE N'%_@_%' AND u.ID <> ISNULL(@MainId, -1)
  AND LOWER(LTRIM(RTRIM(u.Email))) <> ISNULL(@MainEmail, N'')
ORDER BY u.ID;

INSERT @Out SELECT N'0 fixtures', N'report, main calibrator, another staff member', N'found',
       IIF(@Item IS NULL OR @ApproverId IS NULL, N'missing', N'found'),
       IIF(@Item IS NULL OR @ApproverId IS NULL, N'FAIL - nothing below can run', N'PASS');

DECLARE @Req BIGINT, @ReqItem BIGINT, @Rev INT, @Err INT, @S NVARCHAR(200), @N INT;
DECLARE @Key1 NVARCHAR(400) = CONCAT(N'orders/', @Order, N'/reports/', @Item, N'/report-u1.pdf');

/* =============================================================================================
   Section 1 - who issues it
   ============================================================================================= */

/* 1a with a separate approver, the main calibrator's Send waits for the approver */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET ReportApproverId = @ApproverId WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId, BaseMbaReportNumber)
    VALUES (@Od, @Item, 1, @MainId, @MainId, @Base);
    SET @Rev = SCOPE_IDENTITY();
    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.IssueReportRevision @LoggedInUserEmail = @MainEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;
    SELECT @S = CONCAT(MAX(status), N'/', MAX(CAST(isIssued AS INT)), N'/', MAX(CAST(isWaitingForApprover AS INT)), N'/',
                       (SELECT Status FROM dbo.CalibrationReportRevision WHERE CalibrationReportRevisionId = @Rev), N'/',
                       (SELECT COUNT(*) FROM dbo.CalibrationReportFile WHERE OrderDetailsItemId = @Item))
    FROM #I;
    INSERT @Out SELECT N'1 who', N'1a main calibrator, separate approver: still Open, waiting', N'Open/0/1/Open/0', @S,
           IIF(@S = N'Open/0/1/Open/0', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 who', N'1a main calibrator waits', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 1b the approver's Send issues it: file registered, correction Issued, request Done with history */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET ReportApproverId = @ApproverId WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason, Status)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong serial', N'InProgress');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req, @Item, @Base);
    SET @ReqItem = SCOPE_IDENTITY();
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId,
                                          BaseMbaReportNumber, CustomerPortalRequestId, CustomerPortalRequestItemId)
    VALUES (@Od, @Item, 1, @MainId, @MainId, @Base, @Req, @ReqItem);
    SET @Rev = SCOPE_IDENTITY();

    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.IssueReportRevision @LoggedInUserEmail = @ApproverEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;

    SELECT @S = CONCAT(MAX(CAST(i.isIssued AS INT)), N'/', MAX(i.requestStatus), N'/',
                       (SELECT CONCAT(Status, N':', IIF(IssuedStorageKey = @Key1, N'key', N'?'), N':', IIF(IssuedByUserId = @ApproverId, N'by', N'?'))
                        FROM dbo.CalibrationReportRevision WHERE CalibrationReportRevisionId = @Rev), N'/',
                       (SELECT CONCAT(COUNT(*), N':', MAX(SourceKind), N':', MAX(UpdateLevel), N':', IIF(MAX(StorageKey) = @Key1, N'key', N'?'),
                                      N':', IIF(MAX(MbaReportNumber) = @Base, N'base', N'?'))
                        FROM dbo.CalibrationReportFile WHERE OrderDetailsItemId = @Item AND IsDeleted = 0), N'/',
                       (SELECT COUNT(*) FROM dbo.CustomerPortalRequestEvent
                        WHERE CustomerPortalRequestId = @Req AND EventType = N'StatusChanged' AND ToStatus = N'Done'))
    FROM #I AS i;
    INSERT @Out SELECT N'1 who', N'1b approver issues: Issued, file 1/u1, request Done + history',
           N'1/Done/Issued:key:by/1:1:1:key:base/1', @S,
           IIF(@S = N'1/Done/Issued:key:by/1:1:1:key:base/1', N'PASS', N'FAIL');

    /* GetReportRevision by id still finds the issued correction; without the id it is gone */
    TRUNCATE TABLE #Rev;
    INSERT #Rev EXEC dbo.GetReportRevision @LoggedInUserEmail = @ApproverEmail, @OrderDetailsItemId = @Item,
        @CalibrationReportRevisionId = @Rev;
    SELECT @N = COUNT(*) FROM #Rev WHERE status = N'Issued' AND reportNumber = CONCAT(@Base, N'u1');
    TRUNCATE TABLE #Rev;
    INSERT #Rev EXEC dbo.GetReportRevision @LoggedInUserEmail = @ApproverEmail, @OrderDetailsItemId = @Item;
    SET @S = CONCAT(@N, N'/', (SELECT COUNT(*) FROM #Rev));
    INSERT @Out SELECT N'1 who', N'1b GetReportRevision: by id Issued u1, open none', N'1/0', @S,
           IIF(@S = N'1/0', N'PASS', N'FAIL');

    /* 1c a retried step with the same file answers issued again; another file is refused */
    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.IssueReportRevision @LoggedInUserEmail = @ApproverEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;
    SELECT @S = CONCAT(MAX(CAST(isIssued AS INT)), N'/', (SELECT COUNT(*) FROM dbo.CalibrationReportFile WHERE OrderDetailsItemId = @Item))
    FROM #I;
    INSERT @Out SELECT N'1 who', N'1c retry with the same file: issued, still one file row', N'1/1', @S,
           IIF(@S = N'1/1', N'PASS', N'FAIL');

    SET @Err = NULL;
    SAVE TRANSACTION BeforeOther;
    BEGIN TRY
        DECLARE @OtherKey NVARCHAR(400) = CONCAT(N'orders/other/reports/', @Item, N'/report-u1.pdf');
        EXEC dbo.IssueReportRevision @LoggedInUserEmail = @ApproverEmail, @CalibrationReportRevisionId = @Rev,
            @OrderDetailsItemId = @Item, @StorageKey = @OtherKey;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
    END CATCH;
    INSERT @Out SELECT N'1 who', N'1c issued already with another file: refused', N'52047', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 52047, N'PASS', N'FAIL');
    IF @@TRANCOUNT > 0 ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 who', N'1b approver issues', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 1d a report without a separate approver is issued by the main calibrator's Send */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET ReportApproverId = @MainId WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId, BaseMbaReportNumber)
    VALUES (@Od, @Item, 1, @MainId, @MainId, @Base);
    SET @Rev = SCOPE_IDENTITY();
    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.IssueReportRevision @LoggedInUserEmail = @MainEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;
    SELECT @S = CONCAT(MAX(CAST(isIssued AS INT)), N'/', (SELECT Status FROM dbo.CalibrationReportRevision WHERE CalibrationReportRevisionId = @Rev))
    FROM #I;
    INSERT @Out SELECT N'1 who', N'1d self-approved: the main calibrator issues', N'1/Issued', @S,
           IIF(@S = N'1/Issued', N'PASS', N'FAIL');

    /* and someone who is neither signer issues nothing */
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId, BaseMbaReportNumber)
    VALUES (@Od, @Item, 2, @MainId, @MainId, @Base);
    SET @Rev = SCOPE_IDENTITY();
    DECLARE @Key2 NVARCHAR(400) = CONCAT(N'orders/', @Order, N'/reports/', @Item, N'/report-u2.pdf');
    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.IssueReportRevision @LoggedInUserEmail = @ApproverEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key2;
    SELECT @S = CONCAT(MAX(CAST(isIssued AS INT)), N'/', MAX(CAST(isWaitingForApprover AS INT))) FROM #I;
    INSERT @Out SELECT N'1 who', N'1d not a signer: nothing issued', N'0/0', @S, IIF(@S = N'0/0', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 who', N'1d self-approved', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Section 2 - refusals
   ============================================================================================= */

/* 2a the original report.pdf (or any other file) is not this update's file */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId, BaseMbaReportNumber)
    VALUES (@Od, @Item, 1, @MainId, @MainId, @Base);
    SET @Rev = SCOPE_IDENTITY();
    DECLARE @Original NVARCHAR(400) = CONCAT(N'orders/', @Order, N'/reports/', @Item, N'/report.pdf');
    EXEC dbo.IssueReportRevision @LoggedInUserEmail = @MainEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Original;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'2 refuse', N'2a the original report.pdf: refused', N'52047', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52047, N'PASS', N'FAIL');

/* 2b a cancelled correction cannot be issued */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId,
                                          BaseMbaReportNumber, Status, ClosedDate)
    VALUES (@Od, @Item, 1, @MainId, @MainId, @Base, N'Cancelled', SYSUTCDATETIME());
    SET @Rev = SCOPE_IDENTITY();
    EXEC dbo.IssueReportRevision @LoggedInUserEmail = @MainEmail, @CalibrationReportRevisionId = @Rev,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'2 refuse', N'2b a cancelled correction: refused', N'52046', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52046, N'PASS', N'FAIL');

/* 2c an unknown caller */
SET @Err = NULL;
BEGIN TRY
    EXEC dbo.IssueReportRevision @LoggedInUserEmail = N'nobody-mba1030t@example.invalid', @CalibrationReportRevisionId = 1,
        @OrderDetailsItemId = @Item, @StorageKey = @Key1;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'2 refuse', N'2c not MBA staff: refused', N'52040', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52040, N'PASS', N'FAIL');

/* =============================================================================================
   Section 4 - the customer's report list serves the latest issued version
   ============================================================================================= */
DECLARE @Contact NVARCHAR(100) =
    (SELECT TOP (1) LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) FROM dbo.CustomerContacts AS cc
     WHERE cc.CustomerId = @Cust AND cc.CustomerContactEmail LIKE N'%_@_%'
       AND EXISTS (SELECT 1 FROM dbo.GetPortalCustomerIds(LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))) AS g WHERE g.CustomerId = @Cust)
     ORDER BY cc.CustomerContactId);

IF @Contact IS NULL
    INSERT @Out SELECT N'4 customer', N'customer report list', N'-', N'-', N'SKIP - no portal contact for the report''s customer';
ELSE
BEGIN TRY
    DROP TABLE IF EXISTS #C;
    CREATE TABLE #C (id INT, orderNumber NVARCHAR(100), reportPath NVARCHAR(400), mbaReportNumber NVARCHAR(110),
                     serialNumber NVARCHAR(100), deviceDescription NVARCHAR(400), deviceManufacturer NVARCHAR(400),
                     deviceModel NVARCHAR(400), calibrationDate VARCHAR(10), reportStatus NVARCHAR(200),
                     reportStatusHeb NVARCHAR(200), customerName NVARCHAR(400), customerDeviceId INT);

    INSERT #C EXEC dbo.GetCustomerCalibrationReports @LoggedInUserEmail = @Contact;
    SELECT @S = CONCAT(IIF(MAX(reportPath) LIKE N'%/report.pdf', N'original', N'?'), N'/', IIF(MAX(mbaReportNumber) = @Base, N'base', N'?'))
    FROM #C WHERE id = @Item;
    INSERT @Out SELECT N'4 customer', N'4a no update: report.pdf, the base number', N'original/base', @S,
           IIF(@S = N'original/base', N'PASS', N'FAIL');

    BEGIN TRAN;
    INSERT dbo.CalibrationReportFile (OrderDetailsItemId, MbaReportNumber, SourceKind, Variant, UpdateLevel, CoversFrom, CoversTo, StorageKey)
    VALUES (@Item, @Base, 1, N'', 1, 1, 1, @Key1);
    TRUNCATE TABLE #C;
    INSERT #C EXEC dbo.GetCustomerCalibrationReports @LoggedInUserEmail = @Contact;
    SELECT @S = CONCAT(IIF(MAX(reportPath) = @Key1, N'u1 file', N'?'), N'/', IIF(MAX(mbaReportNumber) = CONCAT(@Base, N'u1'), N'u1 number', N'?'),
                       N'/', COUNT(*))
    FROM #C WHERE id = @Item;
    INSERT @Out SELECT N'4 customer', N'4b issued u1: its file and number, still one row', N'u1 file/u1 number/1', @S,
           IIF(@S = N'u1 file/u1 number/1', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'4 customer', N'4 customer report list', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Nothing left behind
   ============================================================================================= */
SELECT @N = (SELECT COUNT(*) FROM dbo.CustomerPortalRequest WHERE Reason LIKE N'MBA1030T%')
          + (SELECT COUNT(*) FROM dbo.CalibrationReportRevision WHERE OrderDetailsItemId = @Item)
          + (SELECT COUNT(*) FROM dbo.CalibrationReportFile WHERE OrderDetailsItemId = @Item);
INSERT @Out SELECT N'9 cleanup', N'no test row left behind', N'0', CAST(@N AS NVARCHAR(10)), IIF(@N = 0, N'PASS', N'FAIL');

SELECT Seq, Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
