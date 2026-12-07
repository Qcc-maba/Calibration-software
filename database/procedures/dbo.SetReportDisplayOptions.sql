/*
    dbo.SetReportDisplayOptions                                                   MBA-1004, MBA-984
    ---------------------------------------------------------------------------------------------
    Saves the Report screen's display choices for one order line, so the second calibrator opens
    the report the way the first calibrator left it (Nofar, MBA-1004, 16/11). Read back through
    dbo.GetOrderDetailsDevices.

    It carries "% of Spec" (dbo.OrderDetailsItems.ShouldShowPercentOfSpec) and, since MBA-984, the
    chamber line's billing cycle count (dbo.OrderDetailsItems.BillingCycles). The other Report-screen
    toggles (Drawing, Colors) are still browser-only; they can join here as further NULL-means-keep
    parameters without breaking an existing caller. Graph is chosen on the Identification screen and
    stays with dbo.AssignProductIdentificationData.

    The line is addressed by its primary key (@OrderDetailId, @OrderDetailsItemId):
    OrderDetailsItemId alone is not unique (STAGE item 112 sits on order lines 54 and 163, 16/11).

    @ShouldShowPercentOfSpec   1 / 0 sets it; NULL leaves the stored value as it is.
    @BillingCycles             a number (0 to 1000) sets it; NULL leaves the stored value as it is.
    @ShouldResetBillingCycles  1 = back to "same as the report" (stores NULL). NULL alone cannot say
                               that, because NULL already means "keep". Not together with a number.

    Refused (51000), so a stale or wrong caller cannot change a report behind the signer's back:
      - an unknown or inactive user, an unknown or deleted line;
      - a "% of Spec" change by the line's report approver, unless they are also its main
        calibrator: the approver signs the report as Calibrator 1 left it. Until MBA-1005 this
        was the second calibrator, who signed second; Calibrator 2 is now a trainee and the
        second signature is the approver's (dbo.OrderDetailsItems.ReportApproverId). Lines saved
        before MBA-1005 get their approver from database/data/Move-SecondCalibratorToReportApprover.sql,
        which runs BEFORE this procedure is deployed; a line with no approver refuses no one here
        (review of PR #100: a fallback to Calibrator 2 would refuse the trainee of a new line);
      - a "% of Spec" change once the report is signed (RemarksLockedDate set, see that column);
      - a billing change by anyone outside @BillingRoles below (Nofar 38607: the Department Head
        role, which is TeamLeader, UserRoleId 2; Super Admin as everywhere else).
    Billing is not part of the report, so it stays editable after signing and is not tied to the
    calibrator slots (Nofar 38607). Re-sending a stored value is NoChange and never refused, so an
    idempotent re-submit does not fail.
    Not enforced: "only the main calibrator may write". MainCalibratorId is NULL on 6,118 of the
    6,186 STAGE lines (16/11), so that rule would refuse almost every line.

    Idempotent. One row: OrderDetailId, OrderDetailsItemId, ShouldShowPercentOfSpec, BillingCycles,
    Outcome (Updated | NoChange).
*/
CREATE OR ALTER PROCEDURE dbo.SetReportDisplayOptions
    @LoggedInUserEmail        NVARCHAR(255),
    @OrderDetailId            INT,
    @OrderDetailsItemId       INT,
    @ShouldShowPercentOfSpec  BIT = NULL,
    @BillingCycles            INT = NULL,
    @ShouldResetBillingCycles BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* MBA-984: who may change the billing cycles, by dbo.UserRoles.UserRoleName. Internal/External
       Validator and Customer Support may join later (Nofar 38607): add their names here, and to
       BILLING_CYCLES_ROLES in the app. */
    DECLARE @BillingRoles TABLE (UserRoleName NVARCHAR(100) PRIMARY KEY);
    INSERT @BillingRoles (UserRoleName) VALUES (N'TeamLeader'), (N'SuperAdmin');

    IF @ShouldResetBillingCycles = 1 AND @BillingCycles IS NOT NULL
        THROW 51000, 'Give either a billing cycle count or a reset, not both.', 1;
    IF @BillingCycles < 0
        THROW 51000, 'The billing cycles cannot be negative.', 1;
    /* the app's MAX_BILLING_CYCLES; a typo (5000 for 50) must not become a billing number */
    IF @BillingCycles > 1000
        THROW 51000, 'The billing cycles cannot be more than 1000.', 1;

    DECLARE @UserId INT, @IsActive BIT, @UserRoleId INT;
    SELECT TOP (1) @UserId = ID, @IsActive = IsActive, @UserRoleId = UserRoleId
    FROM dbo.Users
    WHERE Email = @LoggedInUserEmail
    ORDER BY IsActive DESC;

    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF ISNULL(@IsActive, 0) = 0
        THROW 51000, 'Inactive user.', 1;

    /* The checks below must see the row the UPDATE writes: without the lock, a report signed (or
       a value saved by someone else) between this read and the UPDATE would slip past them. Any
       THROW rolls the transaction back (XACT_ABORT ON). */
    BEGIN TRANSACTION;

    DECLARE @Current BIT, @CurrentBilling INT, @MainId INT, @ApproverId INT, @LockedDate DATETIME2(0);
    SELECT @Current        = ShouldShowPercentOfSpec,
           @CurrentBilling = BillingCycles,
           @MainId         = MainCalibratorId,
           @ApproverId     = ReportApproverId,   -- MBA-1005
           @LockedDate     = RemarksLockedDate
    FROM dbo.OrderDetailsItems WITH (UPDLOCK, HOLDLOCK)
    WHERE OrderDetailId = @OrderDetailId
      AND OrderDetailsItemId = @OrderDetailsItemId
      AND IsDeleted = 0;

    IF @@ROWCOUNT = 0
        THROW 51000, 'Unknown order line.', 1;

    DECLARE @WouldChange BIT =
        CASE WHEN @ShouldShowPercentOfSpec IS NOT NULL AND @ShouldShowPercentOfSpec <> @Current
             THEN 1 ELSE 0 END;

    DECLARE @BillingWouldChange BIT =
        CASE WHEN @ShouldResetBillingCycles = 1 AND @CurrentBilling IS NOT NULL THEN 1
             WHEN @BillingCycles IS NOT NULL
                  AND (@CurrentBilling IS NULL OR @BillingCycles <> @CurrentBilling) THEN 1
             ELSE 0 END;

    IF @WouldChange = 1 AND @ApproverId = @UserId AND (@MainId IS NULL OR @MainId <> @UserId)
        THROW 51000, 'The report approver cannot change the report options.', 1;
    IF @WouldChange = 1 AND @LockedDate IS NOT NULL
        THROW 51000, 'The report is signed; its options can no longer change.', 1;

    /* the app maps this exact text to its own message */
    IF @BillingWouldChange = 1
       AND NOT EXISTS (SELECT 1
                       FROM dbo.UserRoles AS ur
                       JOIN @BillingRoles AS br ON br.UserRoleName = ur.UserRoleName
                       WHERE ur.UserRoleId = @UserRoleId)
        THROW 51000, 'Only a department head can change the billing cycles.', 1;

    /* UpdatedDate / UpdateUserID are left alone: DBA/sql/02_usp_SyncHealthCheck.sql reads
       MAX(UpdatedDate) on this table as the last sync time, and a report option is not a sync */
    IF @WouldChange = 1 OR @BillingWouldChange = 1
        UPDATE dbo.OrderDetailsItems
        SET ShouldShowPercentOfSpec = IIF(@WouldChange = 1, @ShouldShowPercentOfSpec, ShouldShowPercentOfSpec),
            BillingCycles           = CASE WHEN @BillingWouldChange = 0 THEN BillingCycles
                                           WHEN @ShouldResetBillingCycles = 1 THEN NULL
                                           ELSE @BillingCycles END
        WHERE OrderDetailId = @OrderDetailId
          AND OrderDetailsItemId = @OrderDetailsItemId
          AND IsDeleted = 0;

    COMMIT TRANSACTION;

    SELECT OrderDetailId,
           OrderDetailsItemId,
           ShouldShowPercentOfSpec,
           BillingCycles,
           Outcome = CASE WHEN @WouldChange = 1 OR @BillingWouldChange = 1 THEN N'Updated' ELSE N'NoChange' END
    FROM dbo.OrderDetailsItems
    WHERE OrderDetailId = @OrderDetailId
      AND OrderDetailsItemId = @OrderDetailsItemId
      AND IsDeleted = 0;
END;
GO
