-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- =============================================
-- Proc:        dbo.ReopenOrder
-- Jira:        MBA-926 "Close an order: who sets status Finished, and when"
-- Description: The one way to move an order OUT of 75 Finished.
--
--   Finished is set when the order's work is over (packer on handover, driver after the customer
--   signs, external calibrator at order summary); the order then leaves the coordinator, validator
--   and packing screens and appears in the calibration history. The ticket's test criteria say
--   closing must not be silently reversible: reopening is a deliberate action, not a side effect
--   of editing the order. So dbo.SetOrderStatus refuses to move a Finished order (51260) and
--   dbo.CreateOrderWorkPlans does the same (51261); this procedure is the deliberate action.
--
--   All or nothing: every order in the list must exist and be Finished, or nothing is written.
--   That keeps it from becoming a second general-purpose status writer. The acting user is
--   recorded in UpdateUserID / UpdatedDate, the same columns the other order writers use.
--
--   Dry run by default (@Apply = 0): every check runs and the rows that WOULD be reopened are
--   returned, nothing is written. @Apply = 1 writes.
--
--   Deliberately cross-source: the caller's SourceId (MABA / SE PHARMA) is not checked. Reopening
--   is an administrator's correction, not a screen action scoped by the user's company; the order
--   numbers are named explicitly and the user is recorded. Revisit if a screen ever calls it.
--
-- Inputs:
--   @OrderNumbers       NVARCHAR(2000)  CSV of order numbers, as dbo.SetOrderStatus takes them
--   @OrderStatus        INT             the OrderStatus to reopen to; anything but Finished
--   @LoggedInUserEmail  NVARCHAR(100)   resolved through dbo.GetSourceFilterByEmail
--   @Apply              BIT = 0         0 = report only, 1 = write
--
-- Errors:
--   51262  unknown user
--   51263  @OrderStatus is not an OrderStatus, or is Finished
--   51264  no order numbers given
--   51265  order number(s) not found
--   51266  order(s) not Finished
--   51267  no OrderStatus named Finished (the status was renamed; same in dbo.SetOrderStatus)
--
-- Returns one row per (would-be) reopened work plan: OrderNumber, OrderWorkPlanId,
-- PreviousStatusId, OrderStatusId.
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[ReopenOrder]
    @OrderNumbers      NVARCHAR(2000),
    @OrderStatus       INT,
    @LoggedInUserEmail NVARCHAR(100),
    @Apply             BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @LoggedInUserId INT;
    SELECT @LoggedInUserId = d.UserId
    FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) AS d;

    IF @LoggedInUserId IS NULL
        THROW 51262, 'ReopenOrder: unknown user. Reopening an order is recorded against the user who does it.', 1;

    DECLARE @FinishedStatusId INT, @TargetIsOrderStatus BIT = 0;

    SELECT @FinishedStatusId = s.StatusId
    FROM [dbo].[Statuses] AS s
    JOIN [dbo].[StatusesCategories] AS sc ON sc.StatusCategoryId = s.StatusCategoryId
    WHERE sc.StatusDescriptionENG = N'OrderStatus' AND s.StatusDescriptionENG = N'Finished';

    /* Without it every check below compares with NULL, finds nothing, and the call returns an
       empty result as if it had worked (review of PR #119). */
    IF @FinishedStatusId IS NULL
        THROW 51267, 'ReopenOrder: no OrderStatus named Finished in dbo.Statuses.', 1;

    IF EXISTS (SELECT 1
               FROM [dbo].[Statuses] AS s
               JOIN [dbo].[StatusesCategories] AS sc ON sc.StatusCategoryId = s.StatusCategoryId
               WHERE sc.StatusDescriptionENG = N'OrderStatus' AND s.StatusId = @OrderStatus)
        SET @TargetIsOrderStatus = 1;

    IF @TargetIsOrderStatus = 0 OR @OrderStatus = @FinishedStatusId
        THROW 51263, 'ReopenOrder: @OrderStatus must be an order status other than Finished.', 1;

    DROP TABLE IF EXISTS #Orders;
    /* Wider than OrderNumber's 20 so a mistyped long value reaches the 51265 "not found" check
       instead of failing the INSERT with a truncation error. */
    CREATE TABLE #Orders (OrderNumber NVARCHAR(100) COLLATE Latin1_General_100_CI_AI_SC PRIMARY KEY);

    INSERT #Orders (OrderNumber)
    SELECT DISTINCT LTRIM(RTRIM(v.Value))
    FROM dbo.ParseCSVToTable(@OrderNumbers) AS v
    WHERE NULLIF(LTRIM(RTRIM(v.Value)), N'') IS NOT NULL;

    IF NOT EXISTS (SELECT 1 FROM #Orders)
        THROW 51264, 'ReopenOrder: no order numbers given.', 1;

    DECLARE @Msg NVARCHAR(2048), @List NVARCHAR(1000);

    SELECT @List = STRING_AGG(CAST(f.OrderNumber AS NVARCHAR(MAX)), N', ')
    FROM #Orders AS f
    WHERE NOT EXISTS (SELECT 1 FROM [dbo].[OrderWorkPlans] AS o WHERE o.OrderNumber = f.OrderNumber);

    IF @List IS NOT NULL
    BEGIN
        SET @Msg = CONCAT(N'ReopenOrder: order(s) not found: ', @List, N'. Nothing was reopened.');
        THROW 51265, @Msg, 1;
    END

    SELECT @List = STRING_AGG(CAST(LTRIM(RTRIM(o.OrderNumber)) AS NVARCHAR(MAX)), N', ')
    FROM [dbo].[OrderWorkPlans] AS o
    JOIN #Orders AS f ON o.OrderNumber = f.OrderNumber
    WHERE ISNULL(o.OrderOverallStatusId, -1) <> @FinishedStatusId;

    IF @List IS NOT NULL
    BEGIN
        SET @Msg = CONCAT(N'ReopenOrder: order(s) not finished: ', @List, N'. Nothing was reopened.');
        THROW 51266, @Msg, 1;
    END

    DECLARE @Reopened TABLE (OrderNumber NVARCHAR(20), OrderWorkPlanId INT, PreviousStatusId INT, OrderStatusId INT);

    IF ISNULL(@Apply, 0) = 0
    BEGIN
        SELECT LTRIM(RTRIM(o.OrderNumber)) AS OrderNumber, o.OrderWorkPlanId,
               o.OrderOverallStatusId AS PreviousStatusId, @OrderStatus AS OrderStatusId
        FROM [dbo].[OrderWorkPlans] AS o
        JOIN #Orders AS f ON o.OrderNumber = f.OrderNumber
        WHERE o.OrderOverallStatusId = @FinishedStatusId
        ORDER BY 1, 2;
        RETURN;
    END

    BEGIN TRAN;

    UPDATE o
    SET o.OrderOverallStatusId = @OrderStatus,
        o.UpdatedDate          = SYSUTCDATETIME(),
        o.UpdateUserID         = @LoggedInUserId
    OUTPUT LTRIM(RTRIM(inserted.OrderNumber)), inserted.OrderWorkPlanId, deleted.OrderOverallStatusId, inserted.OrderOverallStatusId
        INTO @Reopened (OrderNumber, OrderWorkPlanId, PreviousStatusId, OrderStatusId)
    FROM [dbo].[OrderWorkPlans] AS o
    JOIN #Orders AS f ON o.OrderNumber = f.OrderNumber
    /* Re-checked here so an order another session moved since the check above is left alone. */
    WHERE o.OrderOverallStatusId = @FinishedStatusId;

    COMMIT;

    SELECT OrderNumber, OrderWorkPlanId, PreviousStatusId, OrderStatusId
    FROM @Reopened
    ORDER BY OrderNumber, OrderWorkPlanId;
END
GO
