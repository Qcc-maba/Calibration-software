/*
    Tests for the report update decision                                                MBA-1030
        dbo.DecideReportUpdateRequest, the MBA-1030 rules in dbo.ResolveCustomerPortalRequest,
        and the staff readers dbo.GetStaffPortalRequestList / GetStaffPortalRequestItems /
        GetPortalRequestHistory.
    ---------------------------------------------------------------------------------------------
    Run against a database with the MBA-1030 objects deployed and
    data/Seed-ReportUpdateNotificationType.sql applied. Anything other than 'PASS' in Result is a
    failure; 'SKIP' means the database holds no row that fits the case, and says which.

    Every case files its own request (inserted the way dbo.CreateCustomerPortalRequest stores it)
    inside its own transaction and rolls it back, so the file
    leaves the database as it found it (the last case checks). The procedures run with XACT_ABORT
    ON, so a THROW dooms the transaction it is in - hence one transaction per case.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
    No address is printed.

        @Decider    an active OperationManager / TeamLeader / SuperAdmin
        @Calibrator an active user with role Calibrator (may not decide)
        @Item       a live report whose MainCalibratorId is an active user, @ItemCust its customer
        @Contact    an active contact of @ItemCust who can see it in the portal, and is not a user
        @OtherCal   another active user who can open the wizard, @Inactive an inactive one
        @ItemNoCal  a live report with no MainCalibratorId, @NoCalCust its customer
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DROP TABLE IF EXISTS #D;
CREATE TABLE #D (id BIGINT, status NVARCHAR(20), updateCause NVARCHAR(20), isBillable BIT,
                 notifiedCalibratorCount INT);
DROP TABLE IF EXISTS #Res;
CREATE TABLE #Res (customerPortalRequestId BIGINT, status NVARCHAR(20));

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(100),
                    Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(80));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Decider NVARCHAR(100), @DeciderId INT, @Calibrator NVARCHAR(100),
        @Item INT, @ItemCust INT, @ItemCalId INT, @Contact NVARCHAR(100),
        @OtherCal INT, @Inactive INT, @ItemNoCal INT, @NoCalCust INT;

SELECT TOP (1) @Decider = LOWER(LTRIM(RTRIM(u.Email))), @DeciderId = u.ID
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND r.UserRoleName IN (N'OperationManager', N'TeamLeader', N'SuperAdmin')
  AND u.Email LIKE N'%_@_%'
ORDER BY u.ID;

SELECT TOP (1) @Calibrator = LOWER(LTRIM(RTRIM(u.Email)))
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND r.UserRoleName = N'Calibrator' AND u.Email LIKE N'%_@_%'
ORDER BY u.ID;

/* a live report of an active calibrator, whose customer has a portal contact who is not a user */
SELECT TOP (1) @Item = it.OrderDetailsItemId, @ItemCust = wp.CustomerId, @ItemCalId = it.MainCalibratorId,
       @Contact = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails     AS od ON od.OrderDetailId   = it.OrderDetailId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderWorkPlans   AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
INNER JOIN dbo.Users            AS u  ON u.ID = it.MainCalibratorId AND u.IsActive = 1
INNER JOIN dbo.CustomerContacts AS cc ON cc.CustomerId = wp.CustomerId AND cc.IsDeleted = 0
                                     AND ISNULL(cc.IsActive, 1) = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
WHERE ISNULL(it.IsDeleted, 0) = 0
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS x
                  WHERE LOWER(LTRIM(RTRIM(x.Email))) = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))))
  AND EXISTS (SELECT 1 FROM dbo.GetPortalCustomerIds(LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))) AS m
              WHERE m.CustomerId = wp.CustomerId)
ORDER BY it.OrderDetailsItemId DESC;

SELECT TOP (1) @OtherCal = u.ID
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND u.ID <> ISNULL(@ItemCalId, 0)
  AND r.UserRoleName IN (N'Calibrator', N'TeamLeader', N'LogisticsManager', N'OperationManager', N'SuperAdmin')
ORDER BY u.ID;

SELECT TOP (1) @Inactive = u.ID FROM dbo.Users AS u WHERE u.IsActive = 0 ORDER BY u.ID;

SELECT TOP (1) @ItemNoCal = it.OrderDetailsItemId, @NoCalCust = wp.CustomerId
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId   = it.OrderDetailId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE ISNULL(it.IsDeleted, 0) = 0 AND it.MainCalibratorId IS NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
ORDER BY it.OrderDetailsItemId DESC;

INSERT @Out SELECT N'0 fixtures', N'decider, calibrator, report with active calibrator + contact',
       N'found', IIF(@Decider IS NULL OR @Calibrator IS NULL OR @Item IS NULL, N'missing', N'found'),
       IIF(@Decider IS NULL OR @Calibrator IS NULL OR @Item IS NULL, N'FAIL - nothing below can run', N'PASS');

DECLARE @Req BIGINT, @Err INT, @N INT, @S NVARCHAR(200), @Json NVARCHAR(400), @ReqItem BIGINT;

/* =============================================================================================
   Section 1 - DecideReportUpdateRequest refusals
   ============================================================================================= */

/* 1a a calibrator may not decide */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1a a Calibrator cannot decide', N'52030', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52030, N'PASS', N'FAIL');

/* 1b unknown cause */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Both';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1b cause must be Lab or Customer', N'52033', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52033, N'PASS', N'FAIL');

/* 1c a request of another type */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'CalibrationExtension', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1c only ReportUpdate requests are decided here', N'52031',
       CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52031, N'PASS', N'FAIL');

/* 1d decided twice */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab';
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Customer';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1d a request is decided once', N'52032', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52032, N'PASS', N'FAIL');

/* 1e calibrator chosen for a report outside the request; 1f not JSON; 1g inactive calibrator */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    SET @Json = CONCAT(N'[{"customerPortalRequestItemId": -1, "calibratorId": ', @OtherCal, N'}]');
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab', @CalibratorAssignments = @Json;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1e choice for a report not in the request', N'52036',
       CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52036, N'PASS', N'FAIL');

SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab', @CalibratorAssignments = N'not json';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 refuse', N'1f choices that are not JSON', N'52036', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52036, N'PASS', N'FAIL');

IF @Inactive IS NULL
    INSERT @Out SELECT N'1 refuse', N'1g inactive calibrator chosen', N'52035', N'-', N'SKIP - no inactive user';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
        SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
        SET @Json = CONCAT(N'[{"customerPortalRequestItemId": ', @ReqItem, N', "calibratorId": ', @Inactive, N'}]');
        EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
            @UpdateCause = N'Lab', @CalibratorAssignments = @Json;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'1 refuse', N'1g inactive calibrator chosen', N'52035', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 52035, N'PASS', N'FAIL');
END;

/* 1h a report with no calibrator, and none chosen */
IF @ItemNoCal IS NULL
    INSERT @Out SELECT N'1 refuse', N'1h report without calibrator', N'52034', N'-', N'SKIP - no such report';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @NoCalCust, N'mba1030-test@example.invalid', @ItemNoCal, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @ItemNoCal ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
        EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
            @UpdateCause = N'Lab';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'1 refuse', N'1h report without calibrator, none chosen', N'52034',
           CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52034, N'PASS', N'FAIL');
END;

/* =============================================================================================
   Section 2 - DecideReportUpdateRequest succeeds
   ============================================================================================= */

/* 2a Lab-caused, original calibrator */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab', @Notes = N'MBA1030T our typo';

    SELECT @S = CONCAT(status, N'/', updateCause, N'/', CAST(isBillable AS INT), N'/', notifiedCalibratorCount) FROM #D;
    INSERT @Out SELECT N'2 decide', N'2a result: InProgress/Lab/not billable/1 calibrator', N'InProgress/Lab/0/1',
           @S, IIF(@S = N'InProgress/Lab/0/1', N'PASS', N'FAIL');

    SELECT @S = CONCAT(Status, N'/', UpdateCause, N'/', IIF(DecidedByUserId = @DeciderId AND DecidedDate IS NOT NULL, N'who+when', N'missing'))
    FROM dbo.CustomerPortalRequest WHERE CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'2 decide', N'2a request row stores decision, decider and date', N'InProgress/Lab/who+when',
           @S, IIF(@S = N'InProgress/Lab/who+when', N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM dbo.CustomerPortalRequestItem
    WHERE CustomerPortalRequestId = @Req AND AssignedCalibratorId = @ItemCalId;
    INSERT @Out SELECT N'2 decide', N'2a item assigned to the original calibrator', N'1', CAST(@N AS NVARCHAR(10)),
           IIF(@N = 1, N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM dbo.CalibratorNotifications AS n
    INNER JOIN dbo.Statuses AS s ON s.StatusId = n.NotificationTypeId AND s.StatusDescriptionENG = N'ReportUpdateNotification'
    WHERE n.CalibratorId = @ItemCalId AND n.OrderDetailItemId = @Item
      AND n.RedirectPage = CONCAT(N'/report-update/', @ReqItem)
      AND n.NotificationText LIKE N'%MBA1030T wrong serial number%' AND n.IsRead = 0 AND n.IsDeleted = 0;
    INSERT @Out SELECT N'2 decide', N'2a calibrator notified: type, reason, link', N'1', CAST(@N AS NVARCHAR(10)),
           IIF(@N = 1, N'PASS', N'FAIL');

    SELECT @S = CONCAT(EventType, N'/', FromStatus, N'>', ToStatus, N'/', UpdateCause, N'/', IIF(UserId = @DeciderId, N'user', N'?'), N'/', Notes)
    FROM dbo.CustomerPortalRequestEvent WHERE CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'2 decide', N'2a history event', N'Decided/New>InProgress/Lab/user/MBA1030T our typo',
           @S, IIF(@S = N'Decided/New>InProgress/Lab/user/MBA1030T our typo', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 decide', N'2a Lab decision', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 2b Customer-caused, another calibrator chosen */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
    SET @Json = CONCAT(N'[{"customerPortalRequestItemId": ', @ReqItem, N', "calibratorId": ', @OtherCal, N'}]');
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Customer', @CalibratorAssignments = @Json;

    SELECT @S = CONCAT(updateCause, N'/', CAST(isBillable AS INT)) FROM #D;
    INSERT @Out SELECT N'2 decide', N'2b Customer-caused is billable', N'Customer/1', @S,
           IIF(@S = N'Customer/1', N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM dbo.CustomerPortalRequestItem
    WHERE CustomerPortalRequestId = @Req AND AssignedCalibratorId = @OtherCal;
    SELECT @N = @N + COUNT(*) FROM dbo.CalibratorNotifications
    WHERE CalibratorId = @OtherCal AND RedirectPage = CONCAT(N'/report-update/', @ReqItem);
    INSERT @Out SELECT N'2 decide', N'2b chosen calibrator assigned and notified', N'2', CAST(@N AS NVARCHAR(10)),
           IIF(@N = 2, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 decide', N'2b Customer decision', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Section 3 - ResolveCustomerPortalRequest on a report update
   ============================================================================================= */

/* 3a staff cannot push a report update forward by status */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'InProgress';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'3 resolve', N'3a staff InProgress on ReportUpdate refused', N'52038', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52038, N'PASS', N'FAIL');

/* 3b rejecting needs a reason */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'  ';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'3 resolve', N'3b reject without a reason refused', N'52039', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52039, N'PASS', N'FAIL');

/* 3c reject with a reason: done, and in the history */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'MBA1030T report is correct';
    SELECT @S = CONCAT(EventType, N'/', FromStatus, N'>', ToStatus, N'/', IIF(UserId IS NOT NULL, N'user', N'?'), N'/', Notes)
    FROM dbo.CustomerPortalRequestEvent WHERE CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'3 resolve', N'3c rejection recorded in history', N'StatusChanged/New>Rejected/user/MBA1030T report is correct',
           @S, IIF(@S = N'StatusChanged/New>Rejected/user/MBA1030T report is correct', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'3 resolve', N'3c reject', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 3d the customer cancels their own: history names the address, no user */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Contact, @CustomerPortalRequestId = @Req,
        @Status = N'Cancelled';
    SELECT @N = COUNT(*) FROM dbo.CustomerPortalRequestEvent
    WHERE CustomerPortalRequestId = @Req AND UserId IS NULL AND ActorEmail = @Contact AND ToStatus = N'Cancelled';
    INSERT @Out SELECT N'3 resolve', N'3d customer cancel recorded with their address', N'1', CAST(@N AS NVARCHAR(10)),
           IIF(@N = 1, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'3 resolve', N'3d customer cancel', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 3d2 once decided, the customer can no longer cancel (the MBA-903 rule, unchanged) */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab';
    EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Contact, @CustomerPortalRequestId = @Req,
        @Status = N'Cancelled';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'3 resolve', N'3d2 customer cannot cancel a decided request', N'52016', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52016, N'PASS', N'FAIL');

/* 3e other request types are unchanged: staff may still set InProgress */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'CalibrationExtension', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'InProgress';
    SELECT @S = status FROM #Res;
    INSERT @Out SELECT N'3 resolve', N'3e other types: staff InProgress still allowed', N'InProgress', @S,
           IIF(@S = N'InProgress', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'3 resolve', N'3e other types', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Section 4 - staff readers
   ============================================================================================= */
DROP TABLE IF EXISTS #L;
CREATE TABLE #L (id BIGINT, requestType NVARCHAR(40), status NVARCHAR(20), customerId INT, customerName NVARCHAR(400),
                 customerNumber NVARCHAR(100), submittedByEmail NVARCHAR(100), createdDate DATETIME2, reason NVARCHAR(1000),
                 notes NVARCHAR(2000), orderNumber NVARCHAR(100), itemCount INT, mbaReportNumbers NVARCHAR(MAX),
                 updateCause NVARCHAR(20), isBillable BIT, decidedByName NVARCHAR(400), decidedDate DATETIME2,
                 resolvedDate DATETIME2, resolutionNotes NVARCHAR(1000));
DROP TABLE IF EXISTS #I;
CREATE TABLE #I (id BIGINT, customerPortalRequestId BIGINT, requestType NVARCHAR(40), orderDetailsItemId INT, orderDetailId INT, orderWorkPlanId INT, orderNumber NVARCHAR(100),
                 mbaReportNumber NVARCHAR(100), serialNumber NVARCHAR(200), deviceDescription NVARCHAR(400),
                 calibrationDate DATETIME2, originalCalibratorId INT, originalCalibratorName NVARCHAR(400),
                 isOriginalCalibratorActive BIT, assignedCalibratorId INT, assignedCalibratorName NVARCHAR(400));
DROP TABLE IF EXISTS #H;
CREATE TABLE #H (id BIGINT, eventType NVARCHAR(20), fromStatus NVARCHAR(20), toStatus NVARCHAR(20),
                 updateCause NVARCHAR(20), notes NVARCHAR(1000), actorName NVARCHAR(400), createdDate DATETIME2);

/* 4a a customer cannot read the staff list */
SET @Err = NULL;
BEGIN TRY
    EXEC dbo.GetStaffPortalRequestList @LoggedInUserEmail = @Contact;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
END CATCH;
INSERT @Out SELECT N'4 read', N'4a a customer contact is refused', N'52040', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52040, N'PASS', N'FAIL');

/* 4b decided request: list, items, history */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Customer';

    TRUNCATE TABLE #L;
    INSERT #L EXEC dbo.GetStaffPortalRequestList @LoggedInUserEmail = @Calibrator, @RequestType = N'ReportUpdate';
    SELECT @S = CONCAT(status, N'/', updateCause, N'/', CAST(isBillable AS INT), N'/', itemCount, N'/',
                       IIF(decidedByName <> N'' AND decidedDate IS NOT NULL, N'who+when', N'missing'))
    FROM #L WHERE id = @Req;
    INSERT @Out SELECT N'4 read', N'4b list shows the decided request', N'InProgress/Customer/1/1/who+when', @S,
           IIF(@S = N'InProgress/Customer/1/1/who+when', N'PASS', N'FAIL');

    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.GetStaffPortalRequestItems @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestId = @Req;
    SELECT @S = CONCAT(COUNT(*), N'/', MAX(IIF(orderDetailsItemId = @Item AND originalCalibratorId = @ItemCalId
                                             AND assignedCalibratorId = @ItemCalId AND isOriginalCalibratorActive = 1, 1, 0)))
    FROM #I;
    INSERT @Out SELECT N'4 read', N'4b items: the report, original and assigned calibrator', N'1/1', @S,
           IIF(@S = N'1/1', N'PASS', N'FAIL');

    SELECT @ReqItem = MIN(id) FROM #I;
    TRUNCATE TABLE #I;
    INSERT #I EXEC dbo.GetStaffPortalRequestItems @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestItemId = @ReqItem;
    SELECT @S = CONCAT(COUNT(*), N'/', MAX(IIF(customerPortalRequestId = @Req AND requestType = N'ReportUpdate', 1, 0))) FROM #I;
    INSERT @Out SELECT N'4 read', N'4b one item by its own id, with its request', N'1/1', @S,
           IIF(@S = N'1/1', N'PASS', N'FAIL');

    TRUNCATE TABLE #L;
    INSERT #L EXEC dbo.GetStaffPortalRequestList @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestId = @Req;
    SELECT @S = CONCAT(COUNT(*), N'/', MAX(IIF(id = @Req, 1, 0))) FROM #L;
    INSERT @Out SELECT N'4 read', N'4b list filtered to one request', N'1/1', @S, IIF(@S = N'1/1', N'PASS', N'FAIL');

    TRUNCATE TABLE #H;
    INSERT #H EXEC dbo.GetPortalRequestHistory @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestId = @Req;
    SELECT @S = STRING_AGG(eventType, N'>') WITHIN GROUP (ORDER BY createdDate, id) FROM #H;
    INSERT @Out SELECT N'4 read', N'4b history: submitted, then decided', N'Submitted>Decided', @S,
           IIF(@S = N'Submitted>Decided', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'4 read', N'4b readers', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Section 5 - review of PR #132
   ============================================================================================= */
DECLARE @NonWizard INT;
SELECT TOP (1) @NonWizard = u.ID
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND r.UserRoleName IN (N'Driver', N'Packing', N'CustomerSupport', N'Coordinator')
ORDER BY u.ID;

/* 5a a request with no reports cannot be decided */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Lab';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5a no reports: refused', N'52044', CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52044, N'PASS', N'FAIL');

/* 5b a Calibrator cannot reject */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Calibrator, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'MBA1030T no';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5b a Calibrator cannot reject a report update', N'52030', CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52030, N'PASS', N'FAIL');

/* 5c cancelling a decided request removes the task and is no longer billable */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Customer';
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Cancelled', @ResolutionNotes = N'MBA1030T customer withdrew by phone';
    SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
    SELECT @S = CONCAT((SELECT COUNT(*) FROM dbo.CalibratorNotifications
                        WHERE RedirectPage = CONCAT(N'/report-update/', @ReqItem) AND IsDeleted = 0), N'/',
                       (SELECT CAST(IsBillable AS INT) FROM dbo.CustomerPortalRequest WHERE CustomerPortalRequestId = @Req));
    INSERT @Out SELECT N'5 review', N'5c cancelled after decision: 0 live tasks, not billable', N'0/0', @S, IIF(@S = N'0/0', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'5 review', N'5c cancel after decision', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 5d the same report given two calibrators */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
    SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
    SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
    SET @Json = CONCAT(N'[{"customerPortalRequestItemId": ', @ReqItem, N', "calibratorId": ', @OtherCal,
                       N'}, {"customerPortalRequestItemId": ', @ReqItem, N', "calibratorId": ', @ItemCalId, N'}]');
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @UpdateCause = N'Lab', @CalibratorAssignments = @Json;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5d one report, two calibrators: refused', N'52036', CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52036, N'PASS', N'FAIL');

/* 5e a user who cannot open the wizard cannot be chosen */
IF @NonWizard IS NULL
    INSERT @Out SELECT N'5 review', N'5e non-wizard role chosen', N'52035', N'-', N'SKIP - no driver/packing/support/coordinator user';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
        VALUES (N'ReportUpdate', @ItemCust, @Contact, @Item, N'MBA1030T wrong serial number');
        SET @Req = SCOPE_IDENTITY();
        INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber, SerialNumber)
        SELECT TOP (1) @Req, x.OrderDetailsItemId, x.MbaReportNumber, x.SerialNumber FROM dbo.OrderDetailsItems AS x
        WHERE x.OrderDetailsItemId = @Item ORDER BY ISNULL(x.IsDeleted, 0), x.OrderDetailId DESC;
        SELECT @ReqItem = CustomerPortalRequestItemId FROM dbo.CustomerPortalRequestItem WHERE CustomerPortalRequestId = @Req;
        SET @Json = CONCAT(N'[{"customerPortalRequestItemId": ', @ReqItem, N', "calibratorId": ', @NonWizard, N'}]');
        EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
            @UpdateCause = N'Lab', @CalibratorAssignments = @Json;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'5 review', N'5e a user who cannot open the wizard cannot be chosen', N'52035', CAST(@Err AS NVARCHAR(10)), IIF(@Err = 52035, N'PASS', N'FAIL');
END;

/* =============================================================================================
   Nothing left behind
   ============================================================================================= */
SELECT @N = (SELECT COUNT(*) FROM dbo.CustomerPortalRequest WHERE Reason = N'MBA1030T wrong serial number')
          + (SELECT COUNT(*) FROM dbo.CalibratorNotifications WHERE NotificationText LIKE N'%MBA1030T%');
INSERT @Out SELECT N'9 cleanup', N'no test row left behind', N'0', CAST(@N AS NVARCHAR(10)), IIF(@N = 0, N'PASS', N'FAIL');


SELECT Seq, Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
