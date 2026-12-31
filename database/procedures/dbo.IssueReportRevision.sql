-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.IssueReportRevision                                                             MBA-1030
    ---------------------------------------------------------------------------------------------
    Issues an updated report (u1, u2, ...) once its last signature is in. Called by the app at the
    end of every Send of a report under correction (an Open dbo.CalibrationReportRevision).

    Who signs it (review of PR #137, rounds 1-2):
      - the first signer is the report's main calibrator (OrderDetailsItems.MainCalibratorId) or the
        calibrator the correction was given to (CalibrationReportRevision.CalibratorId - Operations
        may choose another one, a trainee included);
      - a report with an approver (ReportApproverId) is issued only by the approver's Send. Anyone
        else's first signature is recorded (FirstSignedByUserId, FirstSignedDate) and the report waits,
        in correction mode, for the approver to sign that version. The approver issues only after a
        first signature (52048) - otherwise the customer would get the uncorrected report - unless
        the approver is also the main calibrator (a self-approved report);
      - a report without an approver is issued by its first signer.
    dbo.DecideReportUpdateRequest refuses to give the correction to the report's own approver
    (52051): one person cannot sign both. Anyone who is neither signer is refused (52049).

    Issuing, in one transaction:
      - registers the PDF in dbo.CalibrationReportFile (SourceKind 1 = app, its UpdateLevel, the
        base report number), by dbo.UpsertCalibrationReportFile's rules - the customer's report list
        then serves this version (dbo.GetCustomerCalibrationReports);
      - closes the correction (Issued, who, when, the file); the results lock ends with it;
      - marks the calibrator's task for that report read;
      - once no correction of the request is left Open, sets the request Done and writes its history.

    Locking (review of PR #137): the request row first, then the correction - the order
    dbo.ResolveCustomerPortalRequest takes them in - so two reports of one request issued at the same
    moment queue instead of each seeing the other still Open (or deadlocking), and the last one sets Done.

    @StorageKey must be exactly this correction's file: orders/<the report's order>/reports/<item>/report-u<level>.pdf.
    The original report.pdf is never registered as an update.

    Calling it again for an Issued correction with the same file is a no-op that answers as if
    issued (the app's Send retries steps); with another file it is refused.

    Returns one row: revisionId, status, isIssued, isWaitingForApprover, requestStatus.

    Errors
        52040  the caller is not an active MBA user
        52046  no such correction for this report, or it was cancelled
        52047  @StorageKey is not this correction's own file
        52048  the report approver sent it before the calibrator did
        52049  the caller signs neither as calibrator nor as approver
        52050  the report has no report number to register the file under
*/
CREATE OR ALTER PROCEDURE dbo.IssueReportRevision
    @LoggedInUserEmail           NVARCHAR(100),
    @CalibrationReportRevisionId INT,
    @OrderDetailsItemId          INT,
    @StorageKey                  NVARCHAR(400)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Email NVARCHAR(100) = LOWER(LTRIM(RTRIM(@LoggedInUserEmail)));
    DECLARE @UserId INT =
        (SELECT TOP (1) u.ID
         FROM dbo.Users AS u
         INNER JOIN dbo.UserRoles AS ur ON ur.UserRoleId = u.UserRoleId
         WHERE LOWER(LTRIM(RTRIM(u.Email))) = @Email AND u.IsActive = 1 AND ur.UserRoleName <> N'Customer'
         ORDER BY u.ID);

    IF @UserId IS NULL
        THROW 52040, 'Only active MBA staff may issue an updated report.', 1;

    SET @StorageKey = LTRIM(RTRIM(@StorageKey));

    /* the request it belongs to, before anything is locked: it is locked first */
    DECLARE @RequestId BIGINT =
        (SELECT rv.CustomerPortalRequestId FROM dbo.CalibrationReportRevision AS rv
         WHERE rv.CalibrationReportRevisionId = @CalibrationReportRevisionId
           AND rv.OrderDetailsItemId = @OrderDetailsItemId);

    BEGIN TRANSACTION;

    DECLARE @RequestStatus NVARCHAR(20);
    IF @RequestId IS NOT NULL
        SELECT @RequestStatus = r.Status
        FROM dbo.CustomerPortalRequest AS r WITH (UPDLOCK, HOLDLOCK)
        WHERE r.CustomerPortalRequestId = @RequestId;

    DECLARE @Status NVARCHAR(20), @OrderDetailId INT, @Level INT, @Base NVARCHAR(100), @AssignedId INT,
            @RequestItemId BIGINT, @IssuedKey NVARCHAR(400), @FirstSignedDate DATETIME2(3);
    SELECT @Status = rv.Status, @OrderDetailId = rv.OrderDetailId, @Level = rv.UpdateLevel,
           @Base = rv.BaseMbaReportNumber, @AssignedId = rv.CalibratorId,
           @RequestItemId = rv.CustomerPortalRequestItemId, @IssuedKey = rv.IssuedStorageKey,
           @FirstSignedDate = rv.FirstSignedDate
    FROM dbo.CalibrationReportRevision AS rv WITH (UPDLOCK, HOLDLOCK)
    WHERE rv.CalibrationReportRevisionId = @CalibrationReportRevisionId
      AND rv.OrderDetailsItemId = @OrderDetailsItemId;

    IF @Status IS NULL OR @Status = N'Cancelled'
        THROW 52046, 'There is no open correction of this report to issue.', 1;

    /* exactly this correction's file, under the report's own order (review of PR #137) */
    DECLARE @OrderNumber NVARCHAR(100) =
        (SELECT wp.OrderNumber
         FROM dbo.OrderDetails AS od
         INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
         WHERE od.OrderDetailId = @OrderDetailId);
    IF @OrderNumber IS NULL
       OR @StorageKey IS NULL
       OR @StorageKey <> CONCAT(N'orders/', @OrderNumber, N'/reports/', @OrderDetailsItemId, N'/report-u', @Level, N'.pdf')
        THROW 52047, 'The file is not this updated report''s own file (orders/<order>/reports/<item>/report-u<level>.pdf).', 1;

    /* already issued: a retried step answers as before; another file is not a retry */
    IF @Status = N'Issued'
    BEGIN
        IF @IssuedKey <> @StorageKey
            THROW 52047, 'This updated report was already issued with another file.', 1;
        COMMIT TRANSACTION;
        SELECT @CalibrationReportRevisionId AS revisionId, N'Issued' AS status, CAST(1 AS BIT) AS isIssued,
               CAST(0 AS BIT) AS isWaitingForApprover, @RequestStatus AS requestStatus;
        RETURN;
    END

    DECLARE @MainId INT, @ApproverId INT, @CurrentNumber NVARCHAR(100);
    SELECT @MainId = x.MainCalibratorId, @ApproverId = NULLIF(x.ReportApproverId, 0),
           @CurrentNumber = NULLIF(LTRIM(RTRIM(x.MbaReportNumber)), N'')
    FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailId = @OrderDetailId AND x.OrderDetailsItemId = @OrderDetailsItemId;

    DECLARE @IsApprover BIT = IIF(@ApproverId IS NOT NULL AND @UserId = @ApproverId, 1, 0);
    DECLARE @IsFirstSigner BIT = IIF(@IsApprover = 0 AND (@UserId = @MainId OR @UserId = @AssignedId), 1, 0);

    IF @IsFirstSigner = 0 AND @IsApprover = 0
        THROW 52049, 'Only the report''s calibrator or its approver can send the updated report.', 1;

    /* a first signature of a report with an approver: recorded, and the approver issues it */
    IF @ApproverId IS NOT NULL AND @IsFirstSigner = 1
    BEGIN
        UPDATE dbo.CalibrationReportRevision
        SET FirstSignedByUserId = @UserId, FirstSignedDate = SYSUTCDATETIME()
        WHERE CalibrationReportRevisionId = @CalibrationReportRevisionId;
        COMMIT TRANSACTION;
        SELECT @CalibrationReportRevisionId AS revisionId, N'Open' AS status, CAST(0 AS BIT) AS isIssued,
               CAST(1 AS BIT) AS isWaitingForApprover, @RequestStatus AS requestStatus;
        RETURN;
    END

    /* the approver signs what the calibrator sent - not before, unless the approver is the main calibrator */
    IF @IsApprover = 1 AND @FirstSignedDate IS NULL AND @UserId <> ISNULL(@MainId, -1)
        THROW 52048, 'The calibrator has not sent this updated report yet; it is signed by the approver after that.', 1;

    /* the number the file is registered under: the correction's base, else the report's own (review of PR #137) */
    SET @Base = COALESCE(NULLIF(LTRIM(RTRIM(@Base)), N''), @CurrentNumber);
    IF @Base IS NULL
        THROW 52050, 'The report has no report number to register the updated file under.', 1;

    /* 1. the file, in the index the customer's report list reads. Written here by the rules of
          dbo.UpsertCalibrationReportFile (one live row per item, variant and level; the covered index
          parsed from the number) rather than by calling it: its result set would come first, and a
          caller that captures this procedure's row with INSERT ... EXEC could not nest another. */
    DECLARE @CoversFrom INT = TRY_CONVERT(INT, RIGHT(@Base,
                                  LEN(@Base) - COALESCE(NULLIF(CHARINDEX(NCHAR(92), @Base), 0),
                                                        NULLIF(CHARINDEX(N'/', @Base), 0),
                                                        LEN(@Base))));
    UPDATE dbo.CalibrationReportFile
    SET MbaReportNumber = LEFT(@Base, 50), SourceKind = 1, StorageKey = @StorageKey,
        CoversFrom = ISNULL(@CoversFrom, CoversFrom), CoversTo = ISNULL(@CoversFrom, CoversTo),
        SyncedAt = SYSUTCDATETIME(), SyncedBy = LEFT(@Email, 100)
    WHERE OrderDetailsItemId = @OrderDetailsItemId AND Variant = N'' AND UpdateLevel = @Level AND IsDeleted = 0;

    IF @@ROWCOUNT = 0
        INSERT dbo.CalibrationReportFile
            (OrderDetailsItemId, MbaReportNumber, SourceKind, Variant, UpdateLevel, CoversFrom, CoversTo, StorageKey, SyncedBy)
        VALUES
            (@OrderDetailsItemId, LEFT(@Base, 50), 1, N'', @Level, ISNULL(@CoversFrom, 1), ISNULL(@CoversFrom, 1),
             @StorageKey, LEFT(@Email, 100));

    /* 2. the correction is closed; the results lock ends with it */
    UPDATE dbo.CalibrationReportRevision
    SET Status              = N'Issued',
        FirstSignedByUserId = COALESCE(FirstSignedByUserId, @UserId),
        FirstSignedDate     = COALESCE(FirstSignedDate, SYSUTCDATETIME()),
        IssuedByUserId      = @UserId,
        IssuedDate          = SYSUTCDATETIME(),
        IssuedStorageKey    = @StorageKey,
        ClosedDate          = SYSUTCDATETIME()
    WHERE CalibrationReportRevisionId = @CalibrationReportRevisionId;

    /* 3. the calibrator's task for this report is done */
    IF @RequestItemId IS NOT NULL
        UPDATE n
        SET IsRead = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        FROM dbo.CalibratorNotifications AS n
        INNER JOIN dbo.Statuses AS s ON s.StatusId = n.NotificationTypeId
        WHERE s.StatusDescriptionENG = N'ReportUpdateNotification'
          AND n.RedirectPage = CONCAT(N'/report-update/', @RequestItemId)
          AND n.IsDeleted = 0 AND n.IsRead = 0;

    /* 4. the request is Done once none of its corrections is still open */
    IF @RequestId IS NOT NULL
       AND @RequestStatus = N'InProgress'
       AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS o
                       WHERE o.CustomerPortalRequestId = @RequestId AND o.Status = N'Open')
    BEGIN
        INSERT dbo.CustomerPortalRequestEvent
            (CustomerPortalRequestId, EventType, FromStatus, ToStatus, Notes, UserId, ActorEmail)
        VALUES
            (@RequestId, N'StatusChanged', N'InProgress', N'Done', N'Updated reports issued.', @UserId, @Email);

        UPDATE dbo.CustomerPortalRequest
        SET Status = N'Done', ResolvedByUserId = @UserId, ResolvedDate = SYSUTCDATETIME()
        WHERE CustomerPortalRequestId = @RequestId;

        SET @RequestStatus = N'Done';
    END

    COMMIT TRANSACTION;

    SELECT @CalibrationReportRevisionId AS revisionId, N'Issued' AS status, CAST(1 AS BIT) AS isIssued,
           CAST(0 AS BIT) AS isWaitingForApprover, @RequestStatus AS requestStatus;
END
GO
