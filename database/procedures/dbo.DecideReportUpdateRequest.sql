-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.DecideReportUpdateRequest                                                       MBA-1030
    ---------------------------------------------------------------------------------------------
    Operations' answer to a customer's "please update this report" request: whose mistake it was,
    and who reissues each report.

    A customer files the request from the portal (dbo.CreateCustomerPortalRequest, RequestType
    'ReportUpdate', one CustomerPortalRequestItem per report, with the reason). Until now nothing
    on the MBA side could act on it. This procedure, in one transaction:

      1. records the decision on the request: UpdateCause 'Lab' (not billed) or 'Customer' (billed),
         who decided and when, and moves it New -> InProgress;
      2. picks the calibrator for every report in it: the report's original calibrator
         (OrderDetailsItems.MainCalibratorId) unless @CalibratorAssignments names someone else, and
         stores it on the item (AssignedCalibratorId);
      3. gives each of those calibrators a notification (dbo.CalibratorNotifications, type
         'ReportUpdateNotification') carrying the report number and the customer's reason, with a
         link to /report-update/<CustomerPortalRequestItemId>;
      4. writes the decision to the request history (dbo.CustomerPortalRequestEvent, 'Decided').

    One decision covers the whole request: it is one customer and one reason (Ezequiel, Jira 38958).

    Who may decide: an active user whose role is OperationManager, TeamLeader or SuperAdmin
    (Ezequiel, 38958) - matched by dbo.UserRoles.UserRoleName, never by id (ids differ between
    STAGE and PROD).

    A request is decided once. Rejecting or cancelling goes through dbo.ResolveCustomerPortalRequest.

    Parameters
        @UpdateCause            'Lab' | 'Customer'
        @Notes                  optional, kept in the history
        @CalibratorAssignments  optional JSON array, one entry per report whose calibrator is NOT
                                the original one:
                                  [{"customerPortalRequestItemId": 12, "calibratorId": 345}]
                                Required for a report whose original calibrator is missing or no
                                longer active (52034).

    Refusals
        52030  caller is not an active Operation Manager / Team Leader / Super Admin
        52031  no such report update request
        52032  the request is no longer New (already decided, rejected or cancelled)
        52033  @UpdateCause is not Lab or Customer
        52034  a report has no active calibrator and none was chosen
        52035  a chosen calibrator is not an active MBA user
        52036  @CalibratorAssignments names a report that is not in this request, or is not valid JSON
        52037  the notification type is missing - run data/Seed-ReportUpdateNotificationType.sql
        52042  a report in the request is already being updated (an Open revision exists)
        52043  a report in the request no longer exists (its row is gone or deleted)
        52044  the request names no report
        52045  a report in the request has no calibration date (the correction keeps the original one)
        52051  a report's approver was chosen as the calibrator of its update (they sign after the calibrator)

    Review of PR #132 (2026-12-15):
      - A request with no reports is refused (52044) instead of "decided" with nobody notified.
      - A calibrator - original or chosen - must be an active user whose role can open the
        calibration wizard (Calibrator, TeamLeader, LogisticsManager, OperationManager, SuperAdmin,
        as the app's viewCalibrationWizard permission): a driver or customer-support user would get
        a task whose link the wizard turns away. An original calibrator without such a role counts
        as missing (52034); a chosen one is refused (52035). The same report chosen twice is 52036.
      - The report row is the one on the request's customer's order (then the one with the request's
        report number): OrderDetailsItemId alone is not unique, and the highest OrderDetailId could
        belong to another customer's order.

    Returns one row: id, status, updateCause, isBillable, notifiedCalibratorCount.

    2026-12-15 - MBA-1030 part 2: the decision also opens the correction.
    ---------------------------------------------------------------------------------------------
    For every report in the request a dbo.CalibrationReportRevision is opened (Status Open) with the
    next update level (1 + the highest already issued, there or in dbo.CalibrationReportFile) and a
    snapshot of the report as it is now. From then on its results are locked
    (dbo.ThrowIfReportResultsLocked) and its remarks unlocked (RemarksLockedDate cleared - the
    remarks are part of what the calibrator may correct; the old value is in the snapshot and comes
    back if the request is rejected or cancelled before the reissue).
    Priority's UC (update report opened) is recorded by the app when the calibrator opens the
    correction, not here: dbo.RecordPriorityStatusEvent must never be able to fail this decision.

    Review of PR #134 (2026-12-15):
      - "Already being updated" (52042) and the level are per report row, (OrderDetailId,
        OrderDetailsItemId): the item id alone is not unique (database/CLAUDE.md).
      - A report without a calibration date is refused (52045): the correction keeps the original
        date, and without one the wizard would save today's.
      - The snapshot also holds each live cycle's tolerances (BeforeCycleTolerances) and each
        sensor-table row's tolerance, serial and report number (BeforePointValues, round 2), so a
        rejected or cancelled request can put them back (dbo.ResolveCustomerPortalRequest).
      - A cancelled correction gives its level back (the level index leaves Cancelled rows out), so
        a report can be decided again after a rejection.
*/
CREATE OR ALTER PROCEDURE dbo.DecideReportUpdateRequest
    @LoggedInUserEmail       NVARCHAR(100),
    @CustomerPortalRequestId BIGINT,
    @UpdateCause             NVARCHAR(20),
    @Notes                   NVARCHAR(1000) = NULL,
    @CalibratorAssignments   NVARCHAR(MAX)  = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Email NVARCHAR(100) = LOWER(LTRIM(RTRIM(@LoggedInUserEmail)));
    SET @UpdateCause = LTRIM(RTRIM(@UpdateCause));
    SET @Notes = NULLIF(LTRIM(RTRIM(@Notes)), N'');
    SET @CalibratorAssignments = NULLIF(LTRIM(RTRIM(@CalibratorAssignments)), N'');

    /* Who may decide */
    DECLARE @DeciderRoles TABLE (UserRoleName NVARCHAR(100) PRIMARY KEY);
    INSERT @DeciderRoles (UserRoleName) VALUES (N'OperationManager'), (N'TeamLeader'), (N'SuperAdmin');

    DECLARE @UserId INT;
    SELECT TOP (1) @UserId = u.ID
    FROM dbo.Users AS u
    INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
    INNER JOIN @DeciderRoles AS d ON d.UserRoleName = r.UserRoleName
    WHERE LOWER(LTRIM(RTRIM(u.Email))) = @Email
      AND u.IsActive = 1
    ORDER BY u.ID;

    IF @UserId IS NULL
        THROW 52030, 'Only an active Operation Manager, Team Leader or Super Admin may decide a report update request.', 1;

    IF @UpdateCause IS NULL OR @UpdateCause NOT IN (N'Lab', N'Customer')
        THROW 52033, 'The update cause must be Lab or Customer.', 1;

    IF @CalibratorAssignments IS NOT NULL AND ISJSON(@CalibratorAssignments) = 0
        THROW 52036, 'The calibrator choices are not valid JSON.', 1;

    DECLARE @NotificationTypeId INT =
        (SELECT TOP (1) s.StatusId
         FROM dbo.Statuses AS s
         INNER JOIN dbo.StatusesCategories AS c ON c.StatusCategoryId = s.StatusCategoryId
         WHERE c.StatusDescriptionENG = N'CalibratorNotificationType'
           AND s.StatusDescriptionENG = N'ReportUpdateNotification'
         ORDER BY s.StatusId);

    IF @NotificationTypeId IS NULL
        THROW 52037, 'The ReportUpdateNotification type is missing; run data/Seed-ReportUpdateNotificationType.sql.', 1;

    BEGIN TRANSACTION;

    /* roles that can open the calibration wizard (the app's viewCalibrationWizard) */
    DECLARE @WizardRoles TABLE (UserRoleName NVARCHAR(100) PRIMARY KEY);
    INSERT @WizardRoles (UserRoleName)
    VALUES (N'Calibrator'), (N'TeamLeader'), (N'LogisticsManager'), (N'OperationManager'), (N'SuperAdmin');

    DECLARE @Status NVARCHAR(20), @Reason NVARCHAR(1000), @CustomerId INT;
    SELECT @Status = r.Status, @Reason = r.Reason, @CustomerId = r.CustomerId
    FROM dbo.CustomerPortalRequest AS r WITH (UPDLOCK, HOLDLOCK)
    WHERE r.CustomerPortalRequestId = @CustomerPortalRequestId
      AND r.RequestType = N'ReportUpdate'
      AND r.IsDeleted = 0;

    IF @Status IS NULL
        THROW 52031, 'No such report update request.', 1;

    IF @Status <> N'New'
        THROW 52032, 'This request has already been decided, rejected or cancelled.', 1;

    /* The reports in the request, with their original calibrator */
    DECLARE @Items TABLE
    (
        CustomerPortalRequestItemId BIGINT PRIMARY KEY,
        OrderWorkPlanId    INT NULL,
        OrderDetailId      INT NULL,
        OrderDetailsItemId INT NULL,
        MbaReportNumber    NVARCHAR(100) NULL,
        OriginalCalibratorId INT NULL,
        ChosenCalibratorId   INT NULL,
        CalibratorId         INT NULL
    );

    INSERT @Items (CustomerPortalRequestItemId, OrderWorkPlanId, OrderDetailId, OrderDetailsItemId,
                   MbaReportNumber, OriginalCalibratorId)
    SELECT i.CustomerPortalRequestItemId, od.OrderWorkPlanId, it.OrderDetailId, i.OrderDetailsItemId,
           COALESCE(NULLIF(it.MbaReportNumber, N''), i.MbaReportNumber), it.MainCalibratorId
    FROM dbo.CustomerPortalRequestItem AS i
    OUTER APPLY
    (
        /* OrderDetailsItemId alone is not unique (database/CLAUDE.md): a row on this customer's
           order first (even a deleted one beats another customer's live row), then the live one,
           then the one carrying the request's report number */
        SELECT TOP (1) x.OrderDetailId, x.MbaReportNumber, x.MainCalibratorId
        FROM dbo.OrderDetailsItems AS x
        LEFT JOIN dbo.OrderDetails   AS xd ON xd.OrderDetailId   = x.OrderDetailId
        LEFT JOIN dbo.OrderWorkPlans AS xw ON xw.OrderWorkPlanId = xd.OrderWorkPlanId
        WHERE x.OrderDetailsItemId = i.OrderDetailsItemId
        ORDER BY CASE WHEN xw.CustomerId = @CustomerId THEN 0 ELSE 1 END,
                 ISNULL(x.IsDeleted, 0),
                 CASE WHEN x.MbaReportNumber = i.MbaReportNumber THEN 0 ELSE 1 END,
                 x.OrderDetailId DESC
    ) AS it
    LEFT JOIN dbo.OrderDetails AS od ON od.OrderDetailId = it.OrderDetailId
    WHERE i.CustomerPortalRequestId = @CustomerPortalRequestId;

    IF NOT EXISTS (SELECT 1 FROM @Items)
        THROW 52044, 'This request names no report.', 1;

    /* Operations' choices */
    IF @CalibratorAssignments IS NOT NULL
    BEGIN
        DECLARE @Chosen TABLE (CustomerPortalRequestItemId BIGINT, CalibratorId INT);
        INSERT @Chosen (CustomerPortalRequestItemId, CalibratorId)
        SELECT j.customerPortalRequestItemId, j.calibratorId
        FROM OPENJSON(@CalibratorAssignments)
             WITH (customerPortalRequestItemId BIGINT '$.customerPortalRequestItemId',
                   calibratorId               INT    '$.calibratorId') AS j;

        IF EXISTS (SELECT 1 FROM @Chosen AS c
                   WHERE c.CustomerPortalRequestItemId IS NULL
                      OR NOT EXISTS (SELECT 1 FROM @Items AS i
                                     WHERE i.CustomerPortalRequestItemId = c.CustomerPortalRequestItemId))
            THROW 52036, 'A calibrator was chosen for a report that is not in this request.', 1;

        IF EXISTS (SELECT 1 FROM @Chosen GROUP BY CustomerPortalRequestItemId HAVING COUNT(*) > 1)
            THROW 52036, 'The same report was given two calibrators.', 1;

        IF EXISTS (SELECT 1 FROM @Chosen AS c
                   WHERE c.CalibratorId IS NULL
                      OR NOT EXISTS (SELECT 1 FROM dbo.Users AS u
                                     INNER JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
                                     INNER JOIN @WizardRoles AS wr ON wr.UserRoleName = ur.UserRoleName
                                     WHERE u.ID = c.CalibratorId AND u.IsActive = 1))
            THROW 52035, 'A chosen calibrator is not an active user who can open the calibration wizard.', 1;

        UPDATE i
        SET ChosenCalibratorId = c.CalibratorId
        FROM @Items AS i
        INNER JOIN @Chosen AS c ON c.CustomerPortalRequestItemId = i.CustomerPortalRequestItemId;
    END

    UPDATE i
    SET CalibratorId = COALESCE(i.ChosenCalibratorId, orig.ID)
    FROM @Items AS i
    LEFT JOIN (dbo.Users AS orig
               INNER JOIN dbo.UserRoles AS ou ON ou.UserRoleId = orig.UserRoleId
               INNER JOIN @WizardRoles AS owr ON owr.UserRoleName = ou.UserRoleName)
        ON orig.ID = i.OriginalCalibratorId AND orig.IsActive = 1;

    IF EXISTS (SELECT 1 FROM @Items WHERE CalibratorId IS NULL)
    BEGIN
        DECLARE @Missing NVARCHAR(MAX) =
            (SELECT STRING_AGG(CAST(COALESCE(MbaReportNumber, CAST(CustomerPortalRequestItemId AS NVARCHAR(20))) AS NVARCHAR(MAX)), N', ')
             FROM @Items WHERE CalibratorId IS NULL);
        DECLARE @MissingMsg NVARCHAR(2000) =
            LEFT(CONCAT(N'These reports have no active calibrator; choose one: ', @Missing), 2000);
        THROW 52034, @MissingMsg, 1;
    END

    /* MBA-1030 part 3 (review of PR #137): the report's approver signs the update after its calibrator, so
       the same person cannot be both - a self-approved report (approver = main calibrator) excepted */
    IF EXISTS (SELECT 1 FROM @Items AS i
               INNER JOIN dbo.OrderDetailsItems AS x
                   ON x.OrderDetailId = i.OrderDetailId AND x.OrderDetailsItemId = i.OrderDetailsItemId
               WHERE NULLIF(x.ReportApproverId, 0) = i.CalibratorId
                 AND x.ReportApproverId <> ISNULL(x.MainCalibratorId, -1))
        THROW 52051, 'The report''s approver cannot also be the calibrator of its update; choose another calibrator.', 1;

    /* every report must still exist, and none may already be under correction */
    IF EXISTS (SELECT 1 FROM @Items AS i
               WHERE i.OrderDetailId IS NULL
                  OR NOT EXISTS (SELECT 1 FROM dbo.OrderDetailsItems AS x
                                 WHERE x.OrderDetailId = i.OrderDetailId
                                   AND x.OrderDetailsItemId = i.OrderDetailsItemId
                                   AND ISNULL(x.IsDeleted, 0) = 0))
        THROW 52043, 'A report in this request no longer exists.', 1;

    /* the correction keeps the original calibration date; without one the wizard would save today's
       (review of PR #134) */
    IF EXISTS (SELECT 1 FROM @Items AS i
               INNER JOIN dbo.OrderDetailsItems AS x
                   ON x.OrderDetailId = i.OrderDetailId AND x.OrderDetailsItemId = i.OrderDetailsItemId
               WHERE x.ActualCalibrationDate IS NULL)
        THROW 52045, 'A report in this request has no calibration date; it cannot be reissued.', 1;

    IF EXISTS (SELECT 1 FROM @Items AS i
               INNER JOIN dbo.CalibrationReportRevision AS rv WITH (UPDLOCK, HOLDLOCK)
                   ON rv.OrderDetailId = i.OrderDetailId AND rv.OrderDetailsItemId = i.OrderDetailsItemId
                  AND rv.Status = N'Open')
    BEGIN
        DECLARE @Busy NVARCHAR(MAX) =
            (SELECT STRING_AGG(CAST(COALESCE(i.MbaReportNumber, CAST(i.OrderDetailsItemId AS NVARCHAR(20))) AS NVARCHAR(MAX)), N', ')
             FROM @Items AS i
             WHERE EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv
                           WHERE rv.OrderDetailId = i.OrderDetailId AND rv.OrderDetailsItemId = i.OrderDetailsItemId
                             AND rv.Status = N'Open'));
        DECLARE @BusyMsg NVARCHAR(2000) =
            LEFT(CONCAT(N'These reports are already being updated: ', @Busy), 2000);
        THROW 52042, @BusyMsg, 1;
    END

    /* 1. the decision */
    UPDATE dbo.CustomerPortalRequest
    SET Status          = N'InProgress',
        UpdateCause     = @UpdateCause,
        DecidedByUserId = @UserId,
        DecidedDate     = SYSUTCDATETIME()
    WHERE CustomerPortalRequestId = @CustomerPortalRequestId;

    /* 2. who reissues each report */
    UPDATE pri
    SET AssignedCalibratorId = i.CalibratorId
    FROM dbo.CustomerPortalRequestItem AS pri
    INNER JOIN @Items AS i ON i.CustomerPortalRequestItemId = pri.CustomerPortalRequestItemId;

    /* 2b. open the correction: next level, snapshot, remarks unlocked */
    INSERT dbo.CalibrationReportRevision
        (OrderDetailId, OrderDetailsItemId, UpdateLevel, CustomerPortalRequestId, CustomerPortalRequestItemId,
         Reason, UpdateCause, CalibratorId, Status,
         BaseMbaReportNumber, BeforeSerialNumber, BeforeNextCalibrationDate, BeforeActualCalibrationDate,
         BeforeTolerance, BeforeHumidityTolerance, BeforeCalibrationStatusId, BeforeRemarksLockedDate,
         BeforeCycleTolerances, BeforePointValues, OpenedByUserId, BeforeCalibrationConclusion)
    SELECT x.OrderDetailId, x.OrderDetailsItemId,
           1 + (SELECT ISNULL(MAX(lv), 0)
                FROM (SELECT MAX(CAST(rv.UpdateLevel AS INT)) AS lv
                      FROM dbo.CalibrationReportRevision AS rv
                      WHERE rv.OrderDetailId = x.OrderDetailId AND rv.OrderDetailsItemId = x.OrderDetailsItemId
                        AND rv.Status = N'Issued'
                      UNION ALL
                      SELECT MAX(CAST(f.UpdateLevel AS INT))
                      FROM dbo.CalibrationReportFile AS f
                      WHERE f.OrderDetailsItemId = x.OrderDetailsItemId AND f.IsDeleted = 0) AS levels),
           @CustomerPortalRequestId, i.CustomerPortalRequestItemId,
           @Reason, @UpdateCause, i.CalibratorId, N'Open',
           NULLIF(x.MbaReportNumber, N''), x.SerialNumber, x.NextCalibrationDate, x.ActualCalibrationDate,
           x.Tolerance, x.HumidityTolerance, x.CalibrationStatusId, x.RemarksLockedDate,
           /* each live cycle's tolerances, so a cancelled correction can put them back */
           (SELECT c.CycleUid AS cycleUid,
                   c.ToleranceValue AS toleranceValue, c.ToleranceStart AS toleranceStart,
                   c.ToleranceEnd AS toleranceEnd,
                   c.SecondaryToleranceValue AS secondaryToleranceValue,
                   c.SecondaryToleranceStart AS secondaryToleranceStart,
                   c.SecondaryToleranceEnd AS secondaryToleranceEnd
            FROM dbo.CalibrationCycles AS c
            WHERE c.OrderDetailsItemId = x.OrderDetailsItemId AND c.IsDeleted = 0
            FOR JSON PATH, INCLUDE_NULL_VALUES),
           /* and each sensor-table row's: a new serial on the device is copied to them (MBA-855), and the
              table saves tolerance, serial and report number per row (review of PR #134, round 2) */
           (SELECT p.MeasurmentPointsToOrderDetailsItemId AS pointId, p.Tolerance AS tolerance,
                   p.SerialNumber AS serialNumber, p.MbaReportNumber AS mbaReportNumber
            FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
            WHERE p.OrderDetailsItemId = x.OrderDetailsItemId AND p.IsDeleted = 0
            FOR JSON PATH, INCLUDE_NULL_VALUES),
           @UserId,
           x.CalibrationConclusion   /* MBA-1074: the issued verdict, put back by a cancelled correction */
    FROM @Items AS i
    INNER JOIN dbo.OrderDetailsItems AS x
        ON x.OrderDetailId = i.OrderDetailId AND x.OrderDetailsItemId = i.OrderDetailsItemId;

    /* UpdatedDate / UpdateUserID left alone, as in dbo.SetCalibrationRemarksLock: the sync health
       check reads MAX(UpdatedDate) on this table as the last sync time */
    UPDATE x
    SET RemarksLockedDate = NULL
    FROM dbo.OrderDetailsItems AS x
    INNER JOIN @Items AS i
        ON x.OrderDetailId = i.OrderDetailId AND x.OrderDetailsItemId = i.OrderDetailsItemId
    WHERE x.RemarksLockedDate IS NOT NULL;

    /* 3. their task. NotificationText is NVARCHAR(200): report number first, then the reason. */
    INSERT dbo.CalibratorNotifications
        (CalibratorId, OrderWorkPlanId, OrderDetailId, OrderDetailItemId, NotificationText,
         CreatedDate, CreateUserId, IsDeleted, IsRead, NotificationTypeId, RedirectPage)
    SELECT i.CalibratorId, i.OrderWorkPlanId, i.OrderDetailId, i.OrderDetailsItemId,
           LEFT(CONCAT(i.MbaReportNumber, N': ', @Reason), 200),
           SYSUTCDATETIME(), @UserId, 0, 0, @NotificationTypeId,
           CONCAT(N'/report-update/', i.CustomerPortalRequestItemId)
    FROM @Items AS i;

    /* 4. history */
    INSERT dbo.CustomerPortalRequestEvent
        (CustomerPortalRequestId, EventType, FromStatus, ToStatus, UpdateCause, Notes, UserId, ActorEmail)
    VALUES
        (@CustomerPortalRequestId, N'Decided', @Status, N'InProgress', @UpdateCause, @Notes, @UserId, @Email);

    COMMIT TRANSACTION;

    SELECT r.CustomerPortalRequestId                                   AS id,
           r.Status                                                    AS status,
           r.UpdateCause                                               AS updateCause,
           r.IsBillable                                                AS isBillable,
           (SELECT COUNT(DISTINCT CalibratorId) FROM @Items)           AS notifiedCalibratorCount
    FROM dbo.CustomerPortalRequest AS r
    WHERE r.CustomerPortalRequestId = @CustomerPortalRequestId;
END
GO
