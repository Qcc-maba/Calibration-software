-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.ResolveCustomerPortalRequest                                                    MBA-903
    ---------------------------------------------------------------------------------------------
    Moves a portal request along - MBA answers it, or the customer withdraws it.

    Two callers, one procedure, and the difference matters:

      MBA staff (@LoggedInUserEmail matches dbo.Users) may set any status.
      The customer who filed it may only set Cancelled, and only while it is still New. Once MBA
      has started work, withdrawing it silently would leave somebody holding a device with no
      record of why.

    Anyone else is refused. The request id alone is not authority to change it - a customer cannot
    resolve another customer's request by guessing a number.

    Approved / Rejected / Done are terminal and stamp ResolvedDate. Re-resolving an already
    terminal request is refused rather than quietly overwriting who answered it and when.

    2026-09-30 - MBA-903: the customer rule now does what the paragraph above says.
    ---------------------------------------------------------------------------------------------
    Two gaps, both on the customer path:
      - "Only while it is still New" was documented but not enforced: a customer could cancel a
        request MBA had already moved to InProgress. It now throws 52016.
      - Ownership was checked against any CustomerContacts row of the request's customer, without
        IsActive - so a contact Priority had marked INACTIVE could still withdraw requests. It is
        now "the request's customer is in dbo.GetPortalCustomerIds for this address", the same set
        dbo.GetCustomerPortalRequestList shows and dbo.CreateCustomerPortalRequest files under: a
        customer can cancel exactly the requests their list shows them.

    2026-12-15 - MBA-1030: history, a row lock, and report updates move through their own steps.
    ---------------------------------------------------------------------------------------------
      - Every change is written to dbo.CustomerPortalRequestEvent ('StatusChanged'): the request
        row keeps only the latest resolver, so the history was lost on the next change.
      - The request row is read under UPDLOCK inside a transaction. Two staff members answering the
        same request at once both passed the "not yet resolved" check and the second silently
        overwrote the first.
      - A ReportUpdate request is moved forward by dbo.DecideReportUpdateRequest (New ->
        InProgress, with the lab/customer decision) and finished when its reports are reissued.
        Setting InProgress / Approved / Done here would skip the decision that sets the price, so
        staff may only Reject or Cancel one here (52038), and a rejection must say why (52039) -
        the customer sees that text in their request list.
      - Part 2: rejecting or cancelling a decided report update cancels the corrections it opened
        (dbo.CalibrationReportRevision, Open -> Cancelled) and puts each report back as it was before
        the decision: serial number, calibration and expiry dates, tolerances (the report's and each
        cycle's), status and the remarks lock (review of PR #134), and each sensor-table row's
        tolerance, serial and report number (round 2).

    Review of PR #132 (2026-12-15):
      - Rejecting or cancelling a ReportUpdate request takes the same roles as deciding one
        (OperationManager, TeamLeader, SuperAdmin; 52030). Other request types are unchanged.
      - Once decided, rejecting or cancelling it also removes the calibrators' tasks
        (ReportUpdateNotification rows linking to its items), so nobody reissues a report for a
        request that was closed.
      - Staff are active users without the Customer role. An inactive or Customer-role dbo.Users row
        no longer counts as MBA staff: such an address goes through the customer rules (52014-52016).
      - SET QUOTED_IDENTIFIER ON at the top: dbo.CustomerPortalRequest has a filtered index, and a
        procedure stored with sqlcmd's default OFF fails its UPDATE with error 1934.
*/
CREATE OR ALTER PROCEDURE dbo.ResolveCustomerPortalRequest
    @LoggedInUserEmail       NVARCHAR(100),
    @CustomerPortalRequestId BIGINT,
    @Status                  NVARCHAR(20),
    @ResolutionNotes         NVARCHAR(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @Status NOT IN (N'New', N'InProgress', N'Approved', N'Rejected', N'Cancelled', N'Done')
        THROW 52011, 'Unknown Status.', 1;

    DECLARE @Email NVARCHAR(100) = LOWER(LTRIM(RTRIM(@LoggedInUserEmail)));

    SET @ResolutionNotes = NULLIF(LTRIM(RTRIM(@ResolutionNotes)), N'');

    BEGIN TRANSACTION;

    DECLARE @CurrentStatus NVARCHAR(20), @OwnerCustomerId INT, @RequestType NVARCHAR(40);
    SELECT @CurrentStatus = r.Status, @OwnerCustomerId = r.CustomerId, @RequestType = r.RequestType
    FROM dbo.CustomerPortalRequest AS r WITH (UPDLOCK, HOLDLOCK)
    WHERE r.CustomerPortalRequestId = @CustomerPortalRequestId
      AND r.IsDeleted = 0;

    IF @CurrentStatus IS NULL
        THROW 52012, 'No such request.', 1;

    IF @CurrentStatus IN (N'Approved', N'Rejected', N'Cancelled', N'Done')
        THROW 52013, 'This request has already been resolved.', 1;

    DECLARE @MbaUserId INT, @MbaRoleName NVARCHAR(100);
    SELECT TOP (1) @MbaUserId = u.ID, @MbaRoleName = ur.UserRoleName
    FROM dbo.Users AS u
    INNER JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
    WHERE LOWER(LTRIM(RTRIM(u.Email))) = @Email
      AND u.IsActive = 1
      AND ur.UserRoleName <> N'Customer'
    ORDER BY u.ID;

    IF @MbaUserId IS NULL
    BEGIN
        /* Not MBA staff - then it must be the customer who filed it, cancelling it. */
        IF NOT EXISTS (SELECT 1 FROM dbo.GetPortalCustomerIds(@Email) AS mine
                       WHERE mine.CustomerId = @OwnerCustomerId)
            THROW 52014, 'This request does not belong to the caller.', 1;

        IF @Status <> N'Cancelled'
            THROW 52015, 'A customer may only cancel their own request.', 1;

        IF @CurrentStatus <> N'New'
            THROW 52016, 'MBA has already started on this request; it can no longer be cancelled.', 1;
    END
    ELSE IF @RequestType = N'ReportUpdate'
    BEGIN
        IF @MbaRoleName NOT IN (N'OperationManager', N'TeamLeader', N'SuperAdmin')
            THROW 52030, 'Only an active Operation Manager, Team Leader or Super Admin may reject or cancel a report update request.', 1;

        IF @Status NOT IN (N'Rejected', N'Cancelled')
            THROW 52038, 'A report update request moves on through its decision and the reissued reports; here it can only be rejected or cancelled.', 1;

        IF @Status = N'Rejected' AND @ResolutionNotes IS NULL
            THROW 52039, 'Give the reason for rejecting a report update request.', 1;
    END

    /* a decided report update: its calibrators' tasks go with it */
    IF @RequestType = N'ReportUpdate' AND @Status IN (N'Rejected', N'Cancelled') AND @CurrentStatus = N'InProgress'
        UPDATE n
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @MbaUserId
        FROM dbo.CalibratorNotifications AS n
        INNER JOIN dbo.Statuses AS s ON s.StatusId = n.NotificationTypeId
        INNER JOIN dbo.CustomerPortalRequestItem AS i
            ON n.RedirectPage = CONCAT(N'/report-update/', i.CustomerPortalRequestItemId)
        WHERE s.StatusDescriptionENG = N'ReportUpdateNotification'
          AND i.CustomerPortalRequestId = @CustomerPortalRequestId
          AND n.IsDeleted = 0;

    INSERT dbo.CustomerPortalRequestEvent
        (CustomerPortalRequestId, EventType, FromStatus, ToStatus, Notes, UserId, ActorEmail)
    VALUES
        (@CustomerPortalRequestId, N'StatusChanged', @CurrentStatus, @Status, @ResolutionNotes,
         @MbaUserId, @Email);

    IF @RequestType = N'ReportUpdate' AND @Status IN (N'Rejected', N'Cancelled')
    BEGIN
        /* Nothing was reissued, so the report goes back to what the customer holds: what the
           calibrator corrected meanwhile (serial, dates, tolerances, status) and the remarks lock
           (review of PR #134). UpdatedDate is left alone, as in dbo.SetCalibrationRemarksLock: the
           sync health check reads it as the last sync time. */
        UPDATE x
        SET SerialNumber          = rv.BeforeSerialNumber,
            NextCalibrationDate   = rv.BeforeNextCalibrationDate,
            ActualCalibrationDate = rv.BeforeActualCalibrationDate,
            Tolerance             = rv.BeforeTolerance,
            HumidityTolerance     = rv.BeforeHumidityTolerance,
            CalibrationStatusId   = rv.BeforeCalibrationStatusId,
            RemarksLockedDate     = rv.BeforeRemarksLockedDate,
            /* MBA-1074: and the issued verdict - a PDF generated during the correction saved its own */
            CalibrationConclusion = rv.BeforeCalibrationConclusion
        FROM dbo.OrderDetailsItems AS x
        INNER JOIN dbo.CalibrationReportRevision AS rv
            ON rv.OrderDetailId = x.OrderDetailId AND rv.OrderDetailsItemId = x.OrderDetailsItemId
        WHERE rv.CustomerPortalRequestId = @CustomerPortalRequestId
          AND rv.Status = N'Open';

        /* and each cycle's tolerances, from the snapshot taken when the correction opened */
        UPDATE c
        SET ToleranceValue          = t.toleranceValue,
            ToleranceStart          = t.toleranceStart,
            ToleranceEnd            = t.toleranceEnd,
            SecondaryToleranceValue = t.secondaryToleranceValue,
            SecondaryToleranceStart = t.secondaryToleranceStart,
            SecondaryToleranceEnd   = t.secondaryToleranceEnd
        FROM dbo.CalibrationReportRevision AS rv
        CROSS APPLY OPENJSON(rv.BeforeCycleTolerances)
            WITH (cycleUid                UNIQUEIDENTIFIER '$.cycleUid',
                  toleranceValue          DECIMAL(18,6)    '$.toleranceValue',
                  toleranceStart          DECIMAL(18,6)    '$.toleranceStart',
                  toleranceEnd            DECIMAL(18,6)    '$.toleranceEnd',
                  secondaryToleranceValue DECIMAL(18,6)    '$.secondaryToleranceValue',
                  secondaryToleranceStart DECIMAL(18,6)    '$.secondaryToleranceStart',
                  secondaryToleranceEnd   DECIMAL(18,6)    '$.secondaryToleranceEnd') AS t
        INNER JOIN dbo.CalibrationCycles AS c
            ON c.CycleUid = t.cycleUid AND c.OrderDetailsItemId = rv.OrderDetailsItemId
        WHERE rv.CustomerPortalRequestId = @CustomerPortalRequestId
          AND rv.Status = N'Open'
          AND rv.BeforeCycleTolerances IS NOT NULL;

        /* and the sensor table's rows: their serial follows the device's (MBA-855) and the table saves
           tolerance, serial and report number per row - left corrected, the next save of the table would
           write the new serial back to the report (review of PR #134, round 2) */
        UPDATE p
        SET Tolerance       = t.tolerance,
            SerialNumber    = t.serialNumber,
            MbaReportNumber = t.mbaReportNumber,
            UpdatedDate     = SYSUTCDATETIME(),
            UpdateUserID    = @MbaUserId
        FROM dbo.CalibrationReportRevision AS rv
        CROSS APPLY OPENJSON(rv.BeforePointValues)
            WITH (pointId         INT           '$.pointId',
                  tolerance       DECIMAL(18,6) '$.tolerance',
                  serialNumber    NVARCHAR(100) '$.serialNumber',
                  mbaReportNumber NVARCHAR(100) '$.mbaReportNumber') AS t
        INNER JOIN dbo.MeasurmentPointsToOrderDetailsItems AS p
            ON p.MeasurmentPointsToOrderDetailsItemId = t.pointId AND p.OrderDetailsItemId = rv.OrderDetailsItemId
        WHERE rv.CustomerPortalRequestId = @CustomerPortalRequestId
          AND rv.Status = N'Open'
          AND rv.BeforePointValues IS NOT NULL;

        UPDATE dbo.CalibrationReportRevision
        SET Status = N'Cancelled', ClosedDate = SYSUTCDATETIME()
        WHERE CustomerPortalRequestId = @CustomerPortalRequestId
          AND Status = N'Open';
    END

    UPDATE dbo.CustomerPortalRequest
    SET Status           = @Status,
        ResolutionNotes  = COALESCE(@ResolutionNotes, ResolutionNotes),
        ResolvedByUserId = @MbaUserId,
        ResolvedDate     = IIF(@Status IN (N'Approved', N'Rejected', N'Cancelled', N'Done'),
                               SYSUTCDATETIME(), NULL)
    WHERE CustomerPortalRequestId = @CustomerPortalRequestId;

    COMMIT TRANSACTION;

    SELECT @CustomerPortalRequestId AS customerPortalRequestId, @Status AS status;
END
