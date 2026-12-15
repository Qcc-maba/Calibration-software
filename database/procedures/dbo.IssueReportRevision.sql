SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.IssueReportRevision                                                             MBA-1030
    ---------------------------------------------------------------------------------------------
    Issues an updated report (u1, u2, ...) once its last signature is in. Called by the app at the
    end of every Send of a report under correction (an Open dbo.CalibrationReportRevision).

    Who completes it - the same rule the app's Priority steps use (resolve-report-signers):
      - a report with a separate approver (ReportApproverId set, not the main calibrator) is issued
        by the approver's Send; the main calibrator's Send leaves it Open, so the approver opens
        the wizard in correction mode and signs the same version;
      - a report without one, or one the main calibrator approves, is issued by the main
        calibrator's Send.
    Anyone else's Send issues nothing.

    Issuing, in one transaction:
      - registers the PDF in dbo.CalibrationReportFile (SourceKind 1 = app, its UpdateLevel, the
        base report number), by dbo.UpsertCalibrationReportFile's rules - the customer's report list
        then serves this version (dbo.GetCustomerCalibrationReports);
      - closes the correction (Issued, who, when, the file); the results lock ends with it;
      - marks the calibrator's task for that report read;
      - once no correction of the request is left Open, sets the request Done and writes its history.

    @StorageKey must be this report's versioned file, orders/<order>/reports/<item>/report-u<level>.pdf:
    the original report.pdf is never registered as an update.

    Calling it again for an Issued correction with the same file is a no-op that answers as if
    issued (the app's Send retries steps); with another file it is refused.

    Returns one row: revisionId, status, isIssued, isWaitingForApprover, requestStatus.

    Errors
        52040  the caller is not an active MBA user
        52046  no such correction for this report, or it was cancelled
        52047  @StorageKey is not this correction's versioned file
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

    BEGIN TRANSACTION;

    DECLARE @Status NVARCHAR(20), @OrderDetailId INT, @Level INT, @Base NVARCHAR(100),
            @RequestId BIGINT, @RequestItemId BIGINT, @IssuedKey NVARCHAR(400);
    SELECT @Status = rv.Status, @OrderDetailId = rv.OrderDetailId, @Level = rv.UpdateLevel,
           @Base = rv.BaseMbaReportNumber, @RequestId = rv.CustomerPortalRequestId,
           @RequestItemId = rv.CustomerPortalRequestItemId, @IssuedKey = rv.IssuedStorageKey
    FROM dbo.CalibrationReportRevision AS rv WITH (UPDLOCK, HOLDLOCK)
    WHERE rv.CalibrationReportRevisionId = @CalibrationReportRevisionId
      AND rv.OrderDetailsItemId = @OrderDetailsItemId;

    IF @Status IS NULL OR @Status = N'Cancelled'
        THROW 52046, 'There is no open correction of this report to issue.', 1;

    /* the versioned file of this correction, and only that */
    IF @StorageKey IS NULL
       OR @StorageKey NOT LIKE N'orders/%'
       OR RIGHT(@StorageKey, LEN(CONCAT(N'/reports/', @OrderDetailsItemId, N'/report-u', @Level, N'.pdf')))
          <> CONCAT(N'/reports/', @OrderDetailsItemId, N'/report-u', @Level, N'.pdf')
        THROW 52047, 'The file is not this updated report''s own file (report-u<level>.pdf).', 1;

    DECLARE @RequestStatus NVARCHAR(20) =
        (SELECT r.Status FROM dbo.CustomerPortalRequest AS r WHERE r.CustomerPortalRequestId = @RequestId);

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

    DECLARE @MainId INT, @ApproverId INT;
    SELECT @MainId = x.MainCalibratorId, @ApproverId = NULLIF(x.ReportApproverId, 0)
    FROM dbo.OrderDetailsItems AS x
    WHERE x.OrderDetailId = @OrderDetailId AND x.OrderDetailsItemId = @OrderDetailsItemId;

    DECLARE @HasSeparateApprover BIT = IIF(@ApproverId IS NOT NULL AND @ApproverId <> ISNULL(@MainId, -1), 1, 0);
    DECLARE @IsLastSigner BIT =
        IIF(   (@HasSeparateApprover = 1 AND @UserId = @ApproverId)
            OR (@HasSeparateApprover = 0 AND @UserId = @MainId), 1, 0);

    IF @IsLastSigner = 0
    BEGIN
        COMMIT TRANSACTION;
        SELECT @CalibrationReportRevisionId AS revisionId, N'Open' AS status, CAST(0 AS BIT) AS isIssued,
               CAST(IIF(@HasSeparateApprover = 1 AND @UserId = @MainId, 1, 0) AS BIT) AS isWaitingForApprover,
               @RequestStatus AS requestStatus;
        RETURN;
    END

    /* 1. the file, in the index the customer's report list reads. Written here by the rules of
          dbo.UpsertCalibrationReportFile (one live row per item, variant and level; the covered index
          parsed from the number) rather than by calling it: its result set would come first, and a
          caller that captures this procedure's row with INSERT ... EXEC could not nest another. */
    DECLARE @CoversFrom INT = TRY_CONVERT(INT, RIGHT(@Base,
                                  LEN(@Base) - COALESCE(NULLIF(CHARINDEX(N'\', @Base), 0),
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
    SET Status           = N'Issued',
        IssuedByUserId   = @UserId,
        IssuedDate       = SYSUTCDATETIME(),
        IssuedStorageKey = @StorageKey,
        ClosedDate       = SYSUTCDATETIME()
    WHERE CalibrationReportRevisionId = @CalibrationReportRevisionId;

    /* 3. the calibrator's task for this report is done */
    IF @RequestItemId IS NOT NULL
        UPDATE n
        SET IsRead = 1, UpdatedDate = GETDATE(), UpdateUserID = @UserId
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
