-- =============================================
-- Proc:        dbo.GetWorkPlanData
-- Description: The live definition, as deployed to STAGE. This file is the current lineage;
--              dbo.GetWorkPlanData.sql and dbo.GetWorkPlanData.PROD.sql are older snapshots and
--              should not be deployed over this one.
--
-- Latest changes (MBA, 30/08)
--   1. PlacementDate is the EARLIEST assignment date rather than every one of them concatenated.
--      An order can run over several days and CarsToOrder holds one row per day, so this column
--      used to read "2026-06-03 00:00:00,2026-06-09 00:00:00,2026-05-14 00:00:00" - unsorted,
--      unparseable, and it made the MAX() over it a string comparison. Product's rule: an order
--      that spans days is dated by its first day. LA26101800 now reports 2026-05-14.
--      Still NVARCHAR and still the same shape as one element of the old list, so no caller has
--      to change. It also answers the "possible bug. Not clear which date should be used"
--      comment that was sitting on the CalibDate line.
--   2. coordinator-orders is limited to work opened in the last three months, plus anything
--      confirmed whose assignment fell in the last week, so an older order still on the road does
--      not disappear. 708 rows -> 467 on STAGE. Scheduling is manual and most orders carry no
--      assignment at all, which is expected - those match on the first leg alone.
--   3. MBA-1026: every sort ends with wp.OrderWorkPlanId (the primary key), in the requested
--      direction, so OFFSET/FETCH paging is deterministic. The work assignment screen now opens on
--      WorkPlanOpenDate DESC, and that column is a date with no time: on STAGE 1,959 rows share
--      120 dates, up to 39 orders on one day, with a 50-row page. Without a unique last key, the
--      order inside a day is undefined and a row can repeat on, or vanish from, the next page.
--      A NULL or blank @OrderBy now means OrderWorkPlanId (the parameter default) instead of
--      building "ORDER BY  OFFSET", which failed. On STAGE since 2026-11-22; NOT on PROD yet.
--   4. MBA-885: the "קוד לקוח" filter (@ClientCode, and @ClientId read as a code) returns the
--      orders of every active customer with that code, not of one picked by TOP (1). See the
--      customer filter block at the top of the body.
--   5. MBA-1046: the work diary (@Page = 'external-orders' with a date range) lists an order
--      when it has a live car day in the week and a live calibrator on that car-day (since
--      2026-12-15 no longer one on no car: emptied car-days are kept). It used to require the calibrator's date to equal the car's
--      date and counted deleted calibrator rows, so LA26104798 (calibrator 08.11, car 11.11)
--      never showed. Its PlacementDate is the first car day inside the week. See the filter
--      block and #CarsAndPlacement.
--   6. MBA-940: the special-care feature is gone - its type-id filter parameter, its three result
--      columns (the id list and the ENG/HEB names), and the two temp tables that fed them, each of
--      which aggregated every OrderDetails row on every call. Not one order detail carries a
--      special-care type (STAGE 0 of 8,027, PROD 0 of 16,718 on 2026-12-13), so every one of those
--      columns was NULL. Deploy only after the app stops sending the parameter, reading the
--      columns and sorting by the id-list column (@OrderBy is spliced into the ORDER BY): until
--      then the filter fails with "not a parameter" and that sort with "invalid column name".
--      @GlobalSearch no longer matches a special-care status name, which no order had.
--      The identifiers are spelled out in the ticket, not here: this header is stored with the
--      procedure, and the ticket's check is that no module mentions them.
--   7. MBA-927: the company filter fails closed. It used to apply only when @LoggedInUserEmail was
--      passed AND resolved to a company, so a call without an e-mail, or by a staff member whose
--      company is unknown, returned both MABA's and SE PHARMA's orders (STAGE: 9 accounts saw
--      SE PHARMA's 117 work plans). Now:
--        - no e-mail, or one that matches no user  -> THROW 51270, no rows;
--        - a user who is not SuperAdmin and has no company -> THROW 51271, no rows;
--        - everyone but SuperAdmin is filtered to their own company, always.
--      The e-mail used to do a second job: sending it also limited the work diary
--      (external-orders with a date range) to the calibrator's own assignments, so screens that
--      wanted everyone's left it out - and with it the company filter. That job is now
--      @ScopeToLoggedInUser (default 0 = everyone's), so the caller always sends the e-mail.
--      Deploy together with the app change that always sends @LoggedInUserEmail and sends
--      @ScopeToLoggedInUser = 1 where it used to send the e-mail to scope: an app that leaves the
--      e-mail out gets 51270. PROD 2026-12-15: every active non-Customer user resolves to a company,
--      so nobody there is denied; work plans with no SourceId: 0 on STAGE, 0 on PROD.
--   8. MBA-1111: EquipmentIds / EquipmentNames name each device once per order, in the order the
--      devices were first added to the order (their first row, deleted rows included, so moving
--      a device onto a car-day does not reshuffle the list). Equipment is saved per car-day since MBA-1111, so a device used on
--      three days has three live rows and was listed three times (STAGE 2026-12-22: 2 orders,
--      6 repeated names; PROD 0). This list stays the order's total for the order row; a screen
--      that shows one day reads that day's rows itself (Jira MBA-1111 39202).
--   9. MBA-1120: two fixes found in the review of MBA-1111.
--      a. The car filter (@CarsIds) returns the orders those cars drive. It used to put the car id
--         where the order id belongs, so it matched orders whose id equalled a car id. With
--         @DateFrom/@DateTo only car-days inside the range count (the coordinator's
--         calibration-date filter sends both as one day): "car 5 on 22.12", not "car 5 ever".
--      b. A device with no name is listed in EquipmentNames as its MABA number (else '-'), so
--         EquipmentNames has as many entries as EquipmentIds. STRING_AGG used to skip it, and
--         every later name then sat next to the wrong id. 0 orders carried one on 2026-12-22.
--         Limit: both lists are NVARCHAR(800) and cut silently past that, names first, so on an
--         order with that many devices the lengths can still differ (size out of scope here).
--  10. MBA-1121: nothing the caller sends is pasted into the SQL text any more.
--      a. The text filters (@ClientName, @Location, @ProductType, @ProducedIn, @DeviceModel,
--         @DeviceNumber, @DeviceManufacturer, @GlobalSearch, @Notes), @WorkPlanOpenDate and the
--         status-name default are bound through sys.sp_executesql. They used to be pasted between
--         quotes, so an apostrophe (a search for צ'ק) failed with a syntax error and a crafted
--         value ran as SQL. %, _ and [ still work as LIKE wildcards, as before.
--      b. @DeviceManufacturer filters itm.OrdersDeviceManufacturer. It named an alias (dm) that
--         the query never joined, so any value failed with "could not be bound". @ProducedIn
--         filters the same column; the app sends only @DeviceManufacturer.
--      c. @OrderBy must name one of this procedure's result columns (brackets and a wp. prefix
--         allowed); anything else sorts by OrderWorkPlanId, as a blank value already did. It was
--         pasted into the ORDER BY unchecked. A sort the app offers on a column this procedure
--         does not return (DeviceManufacturer, DeviceModel, DeviceNumber) used to fail with
--         "Invalid column name" and now falls back too.
--      d. @Page no longer appears in the SQL text: it sat inside two commented-out lines,
--         where a line break in the value ended the comment.
--
-- Earlier: 'Finished' (status 75) leaves the working screens and is what @Page =
--          'calibration-history' asks for; ClientConfirmationStatus falls back to 'New' (חדש).
-- =============================================
-- =============================================
-- Proc:        dbo.GetWorkPlanData
-- Jira:        MBA — "אישור תיאום כיול ע"י הלקוח" (order-approval by e-mail)
-- Description: Verbatim copy of the live dbo.GetWorkPlanData with ONE behavioural change:
--              the fallback ClientConfirmationStatus for orders whose
--              OrderWorkPlans.ClientConfirmationStatusId is NULL is now 'New' (חדש)
--              instead of 'Pending' (ממתין).
--
--              Why: 'Pending' now means "a coordination e-mail was sent and we are waiting
--              for the customer to answer" — it is the status that triggers the mail. Orders
--              that arrived from the Priority sync and were never sent to the customer must
--              not look pending; they are 'New'. (On STG that is ~990 of ~997 orders.)
--
--              Requires dbo.ClientConfirmationStatus.New.seed.sql to have run first, otherwise
--              @ClientConfirmationStatusDefault resolves to NULL.
--
-- Everything below this header is the live definition as of the change, only
-- CREATE OR ALTER PROCEDURE -> CREATE OR ALTER PROCEDURE and the one WHERE line differ.
-- =============================================
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 03/04/2025
-- Description:	Get work plan data
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[GetWorkPlanData]
    @PageNumber AS INT = 1,                  -- Resulting page for pagination, starting in 1
    @RowsOfPage AS INT = 50,                 -- Result page size
    @OrderBy AS NVARCHAR(MAX) = 'OrderWorkPlanId',      -- OrderBy column
    @OrderByAsc AS BIT = 1,                  -- OrderBy direction (ASC/DESC)
    -- Filter parameters (all nullable)
	@ClientName NVARCHAR(255) = NULL,
	@Date DATE = NULL,
	@MainCategory NVARCHAR(100) = NULL,
	@SecondCategory NVARCHAR(100) = NULL,
	@Location NVARCHAR(100) = NULL,
	@ProductType NVARCHAR(100) = NULL,
	@ProducedIn NVARCHAR(255) = NULL,
	@DeviceModel NVARCHAR(100) = NULL,
	@DateFrom DATETIME2(0) = NULL,
	@DateTo DATETIME2(0) = NULL,
	@DeviceNumber NVARCHAR(20) = NULL,
	@DeviceManufacturer NVARCHAR(255) = NULL,
	@AssignedCalibratorsIds NVARCHAR(MAX) = NULL, -- -1 means that we should include orders with empty calibrator
	@EquipmentIds NVARCHAR(MAX) = NULL,
	@OrderNumber NVARCHAR(MAX) = NULL,
	@GlobalSearch NVARCHAR(200) = NULL,
	@WorkPlanOpenDate DATETIME2(0) = NULL,
	@CarsIds NVARCHAR(MAX) = NULL,
	@Notes NVARCHAR(255) = NULL,
	@Page NVARCHAR(100),
	@LoggedInUserEmail NVARCHAR(50) = NULL,
	@ExcludeRejectedOrders BIT = 0,
	@ClientId INT = NULL,
	-- MBA-806/filter fix: the "קוד לקוח" field is Customers.CustomerCode (NVARCHAR, can be
	-- alphanumeric e.g. 'T005585') and is NOT Customers.CustomerId. Prefer this parameter.
	@ClientCode NVARCHAR(50) = NULL,
	-- MBA-927: 1 = the work diary lists only the signed-in calibrator's assignments. It used to be
	-- implied by passing @LoggedInUserEmail, which is now required on every call.
	-- Exception, kept on purpose: a SuperAdmin always gets everyone's assignments, even with 1. That
	-- is what the diary did before (a SuperAdmin's NULL company skipped the calibrator filter), and
	-- the app sends 1 on every diary call.
	@ScopeToLoggedInUser BIT = 0
AS

BEGIN
    SET NOCOUNT ON;
	SET ANSI_WARNINGS OFF;

	/* ---------------------------------------------------------------------------------
	   Customer filter resolution (MBA: "קוד לקוח" returned the wrong customer / no rows).
	   Customers has THREE different ids and their ranges overlap:
	     CustomerId           - local surrogate key, what OrderWorkPlans.CustomerId points at
	     CustomerIdFromSource - Priority CUST
	     CustomerCode         - the HP / קוד לקוח the user types on screen
	   Example: code 877 = 'אלכם מדיקל' (CustomerId 4428), while CustomerId 877 is a
	   different company ('פינקלמן') with no work plans - so filtering by the typed code
	   against CustomerId silently returned an empty screen.
	   @ClientCode is the correct input. @ClientId is kept for back-compat and is resolved
	   as a CODE first, falling back to a real CustomerId.

	   MBA-885: a code resolves to EVERY active customer carrying it, not to one of them.
	   CustomerCode is not unique: on STAGE 30 codes are shared by two non-deleted customers
	   each (60 rows; e.g. T000070 = CustomerId 4702 and 11042). The previous TOP (1) with no
	   ORDER BY kept one of the two at random, so the screen showed one company's orders and
	   could show the other's on the next call. None of those 60 customers has a work plan on
	   STAGE yet, so this changes no result today. The ids go into #ClientCustomerIds and are
	   joined like the other id filters, so the typed code is never spliced into @sql.
	   --------------------------------------------------------------------------------- */
	-- A blank or padded code is no filter / the trimmed code, not "no customer has code ''".
	SET @ClientCode = NULLIF(LTRIM(RTRIM(@ClientCode)), N'');

	DROP TABLE IF EXISTS #ClientCustomerIds;
	CREATE TABLE #ClientCustomerIds (CustomerId INT NOT NULL PRIMARY KEY);
	DECLARE @FilterByClient BIT = IIF(@ClientCode IS NOT NULL OR @ClientId IS NOT NULL, 1, 0);

	IF @ClientCode IS NOT NULL
	BEGIN
		INSERT INTO #ClientCustomerIds (CustomerId)
		SELECT DISTINCT c.CustomerId
		FROM dbo.Customers AS c
		WHERE c.CustomerCode = @ClientCode AND ISNULL(c.IsDeleted, 0) = 0;
		-- unknown code -> #ClientCustomerIds stays empty -> the JOIN returns no rows
	END
	ELSE IF @ClientId IS NOT NULL
	BEGIN
		INSERT INTO #ClientCustomerIds (CustomerId)
		SELECT DISTINCT c.CustomerId
		FROM dbo.Customers AS c
		WHERE c.CustomerCode = CAST(@ClientId AS NVARCHAR(20)) AND ISNULL(c.IsDeleted, 0) = 0;

		-- no such code -> treat it as a real CustomerId, with the same IsDeleted rule as the code lookup
		IF NOT EXISTS (SELECT 1 FROM #ClientCustomerIds)
			INSERT INTO #ClientCustomerIds (CustomerId)
			SELECT c.CustomerId FROM dbo.Customers AS c
			WHERE c.CustomerId = @ClientId AND ISNULL(c.IsDeleted, 0) = 0;
	END

	DECLARE @LoggedInUserId INT = 0
	DECLARE @SourceId TINYINT
	DECLARE @IsSuperAdmin BIT = 0
	DECLARE @UserFound BIT = 0

	SELECT
	 @LoggedInUserId  = d.UserId
	,@SourceId = d.SourceId
	,@IsSuperAdmin = d.IsSuperAdmin
	,@UserFound = 1
	FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

	/* MBA-927: deny, do not widen. A NULL SourceId means "every company" only for SuperAdmin. */
	IF @UserFound = 0
		THROW 51270, N'Access denied: the signed-in user could not be identified. GetWorkPlanData needs @LoggedInUserEmail of an existing user.', 1;
	/* The fix for 51271 is database/data/Set-UserSource.sql. A SuperAdmin who creates a user on an
	   outside domain stores no company (CreateUserRecord stamps the creator's, and a SuperAdmin has
	   none), so that user lands here until the company is set. */
	IF @IsSuperAdmin = 0 AND @SourceId IS NULL
		THROW 51271, N'Access denied: the user''s company (MABA or SE PHARMA) could not be determined. An administrator must set the company on the user (Users.SourceId).', 1;
	SET @ScopeToLoggedInUser = ISNULL(@ScopeToLoggedInUser, 0)

	/*
	Filter logic by page
	/coordinator-orders - @page = ‘coordinator-orders’ 
	/external-schedule - @page = ‘external-schedule’
	/internal-orders - @page = ‘internal-orders’
	/calibration-wizard - @page = ‘calibration-wizard’ 
	/external-orders - @page = 'external-orders'
	*/
	/*-------------------------------------------------*/
	/* MBA-902 / MBA-293 AC1: "As soon as Calibrator finishes calibration and generates the report,
	   the Validator should see the calibration validation screen." The validator pages had no status
	   filter at all - internal-validator, external-validator and internal-orders returned an
	   identical 500 rows - so the screen listed orders that had not been calibrated yet, which is
	   why every CRM-sourced column on it came back empty.
	   MBA-293 AC1 is "finishes calibration AND GENERATES THE REPORT", and the report number is the
	   report - so a device belongs on the validator screen once it HAS one. That is the test used
	   below, and it is the only one that holds up in the data: CalibrationStatusId is set on 91 of
	   3,823 items, and 3,470 of the 3,471 items carrying a real report number have no calibration
	   status at all. Filtering on the status instead produced 49 orders of which 43 showed a blank
	   report number, which is the opposite of what the screen is for.
	   The status list is kept here for when the lifecycle is actually maintained. */
	DECLARE @ValidatorDeviceStatuses NVARCHAR(200) = N'29,32,33,34,35,36,37,38'
	/* The eight device statuses the design actually defines - Figma node 5429-395, the legend MBA-293
	   links. In screen order: 37 ממתין לכיול, 38 כיול, 36 ממתין לחתימה, 35 ממתין להערות,
	   34 לא ניתן לקבוע, 32 נבדק עומד, 33 נבדק - לא עומד, 29 מוכן לאריזה.

	   23 CalibrationSuccess (כיול הצליח) is NOT one of them and was wrongly listed here before. It is
	   also the status the system writes most: of the 90 items that carry any calibration status,
	   71 are 23, 16 are 33 and 3 are 32. Every other status in the category, including five of the
	   eight the design defines, has never been written once.

	   Note the near-duplicate pairs in dbo.Statuses: the design's ממתין לכיול and כיול are 37 and 38,
	   while 19 WaitingForCalibration and 20 InCalibration say the same thing and are what the
	   front-end constant maps to. Both pairs are unused, so nothing depends on the answer yet. */

	DECLARE @ExtIntFilter BIT = NULL

	/* MBA-902: external-validator and internal-validator were in neither list, so both pages
	   returned the same rows. The mechanism was already here and coordinator-orders uses it -
	   od.IsInHouse is the internal/external definition in this system. */
	IF @Page IN (N'external-schedule',N'external-orders',N'coordinator-orders',N'external-validator') SET @ExtIntFilter = 0 -- IsInHouse = 0 for external orders

	IF @Page IN (N'internal-orders',N'internal-validator') SET @ExtIntFilter = 1 -- IsInHouse = 1 for internal orders
	--validator-orders
	/*-------------------------------------------------*/

	/* MBA-1121 (header item 10c): @OrderBy is pasted into the ORDER BY, so only a column this
	   procedure returns gets through, spelled as in the list below. Brackets and a wp. prefix are
	   dropped first (the app sends bare names; [wp].[OrderWorkPlanId] still means the key). A
	   blank, unknown or crafted value sorts by OrderWorkPlanId, as a blank one already did. */
	DECLARE @OrderByName NVARCHAR(MAX) = LTRIM(RTRIM(REPLACE(REPLACE(ISNULL(@OrderBy, N''), N'[', N''), N']', N'')))
	IF @OrderByName LIKE N'wp.%' SET @OrderByName = LTRIM(SUBSTRING(@OrderByName, 4, LEN(@OrderByName)))

	SET @OrderBy = N'OrderWorkPlanId'
	SELECT @OrderBy = rc.ColumnName
	FROM (VALUES (N'OrderNumber'),(N'CalibDate'),(N'CustomerId'),(N'OrderWorkPlanId'),(N'ClientName'),
	             (N'Location'),(N'WorkPlanOpenDate'),(N'Cars'),(N'EquipmentIds'),(N'EquipmentNames'),
	             (N'Calibrators'),(N'CoordinatorMabaNumber'),(N'Notes'),(N'MainCategory'),(N'IsCancelled'),
	             (N'CustomerPackingExists'),(N'ExpectedReturnDate'),(N'ActualReturnDate'),
	             (N'CalibratorMabaNumber'),(N'HasContactInfo'),(N'ShippingDoc'),(N'LatestOrderNote'),
	             (N'OrderNotesCount'),(N'ClientConfirmationStatus'),(N'ShipTypeDesc'),(N'PrintedReport'),
	             (N'ReceivingDate'),(N'WorkPlanStatus'),(N'CustomerComment'),(N'OrderInstructions'),
	             (N'PlacementDate'),(N'BoxesCount'),(N'ItemsCount')) AS rc (ColumnName)
	WHERE rc.ColumnName = @OrderByName

	/* MBA-1026: a unique last sort key, so a page boundary inside a run of equal values is stable.
	   Captured here, before the blocks below rewrite @OrderBy and set @OrderByAsc to NULL.
	   Left out when the caller already sorts by the key: SQL Server rejects the same column twice
	   in one ORDER BY (Msg 169). */
	DECLARE @TieBreak NVARCHAR(100) =
		CASE WHEN @OrderBy = N'OrderWorkPlanId'
		     THEN N''
		     ELSE CONCAT(N', wp.[OrderWorkPlanId]', CASE WHEN @OrderByAsc = 0 THEN N' DESC' ELSE N' ASC' END)
		END

	/* MBA-902: the sparse CRM columns. Sorting one of them ascending put every empty row first, so
	   the screen opened on nothing but dashes even though values exist further down - 6 of 38 rows
	   carry a report number and 11 carry the return dates. Rows that HAVE a value now always come
	   first and the requested direction orders them, the same treatment Cars, Calibrators and
	   EquipmentNames already get below.
	   The expressions are repeated rather than referenced by alias: ORDER BY may use a select-list
	   alias on its own, but not wrapped inside IIF, and CalibratorMabaNumber is a correlated
	   subquery rather than a plain column. */
	DECLARE @SortExpr NVARCHAR(MAX) = NULL

	IF @OrderBy = N'CalibratorMabaNumber' SET @SortExpr = N'(SELECT MIN(i9.MbaReportNumber) FROM [dbo].[OrderDetailsItems] as i9 JOIN [dbo].[OrderDetails] as od9 ON od9.OrderDetailId = i9.OrderDetailId WHERE od9.OrderWorkPlanId = wp.[OrderWorkPlanId] AND ISNULL(od9.IsDeleted,0) = 0 AND ISNULL(i9.IsDeleted,0) = 0 AND i9.MbaReportNumber LIKE ''[0-9][0-9][0-9][0-9][0-9][0-9][0-9]/%'')'
	IF @OrderBy = N'ExpectedReturnDate'   SET @SortExpr = N'MAX(itm.ExpectedReturnDate)'
	IF @OrderBy = N'ActualReturnDate'     SET @SortExpr = N'MAX(itm.ActualReturnDate)'

	IF @SortExpr IS NOT NULL
	BEGIN
		SET @OrderBy = CONCAT(N'IIF(', @SortExpr, N' IS NULL,1,0) ASC, ', @SortExpr, N' ',
		                      CASE WHEN @OrderByAsc = 0 THEN N'DESC' ELSE N'ASC' END)
		SET @OrderByAsc = NULL
	END

	IF @OrderBy IN (N'Cars')
		BEGIN
		SET @OrderBy = CONCAT(N'IIF([Cars] IS NULL,0,1) ',CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END ,N' ,IIF([Calibrators] IS NULL,0,1)', N' ,IIF([EquipmentNames] IS NULL,0,1)')

		SET @OrderByAsc = NULL
		END

	IF @OrderBy IN (N'Calibrators')
		BEGIN
		SET @OrderBy = CONCAT(N' IIF([Cars] IS NULL,0,1) DESC',N' ,IIF([Calibrators] IS NULL,0,1) ',CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END , N' ,IIF([EquipmentNames] IS NULL,0,1)')

		SET @OrderByAsc = NULL
		END

	IF @OrderBy IN (N'EquipmentNames')
		BEGIN
		SET @OrderBy = CONCAT(N' IIF([Cars] IS NULL,0,1) DESC',N' ,IIF([Calibrators] IS NULL,0,1) DESC', N' ,IIF([EquipmentNames] IS NULL,0,1)',CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END )

		SET @OrderByAsc = NULL
		END	
    /*Apply filter by orders on external order page to get only orders assigned by calibrator for specific date*/
	DECLARE @FilterExternalOrdersForCalibrator BIT = 0
    IF @Page = N'external-orders' AND @DateFrom IS NOT NULL AND @DateTo IS NOT NULL
		BEGIN
			SET @FilterExternalOrdersForCalibrator = 1

			DROP TABLE IF EXISTS #FilterExternalOrdersForCalibrator
			CREATE TABLE #FilterExternalOrdersForCalibrator
			(
			[OrderWorkPlanId] INT,
			[FirstCarDay] DATE   -- MBA-1046: the first car-day in the range that qualified the order
			)
			/* MBA-1046: the work diary (external calibrations -> work diary) is driven by the CAR day.
			   An order is in the week when it has a live car day in the range and a live
			   calibrator row (the logged-in calibrator's, or anyone's for staff) that rides that
			   car on that day (no longer a calibrator on no car: MBA-1046, 2026-12-15).
			   dbo.AssignCalibratorsToOrder writes a
			   calibrator with the order's start date and no car, and dbo.AssignCarToOrder did
			   not adopt such a row, so the old rule "calibrator date = car date" dropped the
			   order whenever the two dates differed (LA26104798: calibrator 08.11, car 11.11).
			   The old rule also counted soft-deleted calibrator rows. */
			INSERT #FilterExternalOrdersForCalibrator([OrderWorkPlanId], [FirstCarDay])
			SELECT c.OrderWorkPlanId, MIN(CAST(c.AssignDate AS DATE))
			FROM [dbo].[CarsToOrder] as c
			WHERE c.IsDeleted = 0
			AND c.AssignDate >= @DateFrom AND c.AssignDate <= @DateTo
			AND EXISTS (
				SELECT 1 FROM [dbo].[CalibratorsToWorkPlan] as cal
				WHERE cal.OrderWorkPlanId = c.OrderWorkPlanId
				AND cal.IsDeleted = 0
				/* MBA-927: was "OR @SourceId IS NULL", which also let an unknown-company user see all */
				AND (cal.CalibratorId = @LoggedInUserId OR @ScopeToLoggedInUser = 0 OR @IsSuperAdmin = 1)
				/* Only the people on that car-day (MBA-1046, 2026-12-15, PR #136): a no-car row no
				   longer qualifies, because a car-day emptied on purpose is now kept and the people
				   taken off it stay on the order with no car. */
				AND cal.CarId = c.CarId AND cal.AssigmentDate = c.AssignDate)
			GROUP BY c.OrderWorkPlanId
		END

	DROP TABLE IF EXISTS #AssignedCalibrators
	CREATE TABLE #AssignedCalibrators
	(
	[OrderWorkPlanId] INT
	)
	INSERT #AssignedCalibrators([OrderWorkPlanId])
	SELECT DISTINCT wp.OrderWorkPlanId FROM dbo.ParseCSVToTable(@AssignedCalibratorsIds) as f
	JOIN [dbo].[CalibratorsToWorkPlan] as wp ON wp.CalibratorId = f.Value and wp.IsDeleted = 0

	IF EXISTS (SELECT 1 FROM dbo.ParseCSVToTable(@AssignedCalibratorsIds) WHERE [Value] = -1)
	INSERT #AssignedCalibrators([OrderWorkPlanId])
	SELECT DISTINCT wp.[OrderWorkPlanId]
	FROM [dbo].[OrderWorkPlans] as wp
	LEFT JOIN [dbo].[CalibratorsToWorkPlan] as cwp ON wp.OrderWorkPlanId = cwp.OrderWorkPlanId and cwp.IsDeleted = 0
	WHERE wp.IsCancelled = 0 AND cwp.OrderWorkPlanId IS NULL

	DROP TABLE IF EXISTS #EquipmentId
	CREATE TABLE #EquipmentId
	(
	[OrderWorkPlanId] INT
	)
	INSERT #EquipmentId([OrderWorkPlanId])
	SELECT DISTINCT ce.OrderWorkPlanId FROM dbo.ParseCSVToTable(@EquipmentIds) as f
	JOIN [dbo].[MeasurementDevicesToOrderHeaders] as ce ON ce.MeasurementDeviceId = f.Value and ce.IsDeleted = 0
	
	DROP TABLE IF EXISTS #CarsIds
	CREATE TABLE #CarsIds
	(
	[OrderWorkPlanId] INT
	)
	/* MBA-1120 (header item 9): the ORDER that a requested car drives on a live car-day. This used
	   to insert the split value itself - the CAR id - and the main query matched it against
	   OrderWorkPlanId, so the car filter returned the orders whose id happened to equal a car id.
	   With a date range (the coordinator's calibration-date filter sends @DateFrom = @DateTo) only
	   the car-days inside it count, the same days #CarsAndPlacement lists in the Cars column -
	   except on external-orders, where Cars lists all of the order's cars. */
	INSERT #CarsIds([OrderWorkPlanId])
	SELECT DISTINCT c.OrderWorkPlanId
	FROM STRING_SPLIT(@CarsIds,',') as sp
    JOIN [dbo].[CarsToOrder] as c ON c.CarId = TRY_CAST(LTRIM(RTRIM(sp.value)) AS INT)
	JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderWorkPlanId = c.OrderWorkPlanId
	WHERE wp.IsCancelled = 0 AND c.IsDeleted = 0
	  AND (@DateFrom IS NULL OR @DateTo IS NULL OR (c.AssignDate >= @DateFrom AND c.AssignDate <= @DateTo))

	IF @MainCategory IS NOT NULL
	BEGIN
	DROP TABLE IF EXISTS #MainCategory
	CREATE TABLE #MainCategory
	(
	[ID] INT
	)
	INSERT #MainCategory([ID])
	SELECT ID FROM [dbo].[MainCategories] as mc WHERE mc.MainCategoryName LIKE CONCAT('%',@MainCategory,'%')
	END

	IF @SecondCategory IS NOT NULL
	BEGIN
	DROP TABLE IF EXISTS #SecondCategory
	CREATE TABLE #SecondCategory
	(
	[ID] INT
	)
	INSERT #SecondCategory([ID])
	SELECT ID FROM [dbo].[SecondaryCategories] as sc WHERE sc.SecondaryCategoryName LIKE CONCAT('%',@SecondCategory,'%')
	END

	DECLARE @ClientConfirmationStatusDefault NVARCHAR(50)
	SELECT
	    @ClientConfirmationStatusDefault = s.StatusDescriptionENG
	FROM [dbo].[StatusesCategories] as c
	JOIN [dbo].[Statuses] as s ON c.StatusCategoryId = s.StatusCategoryId
	WHERE c.StatusDescriptionENG = N'ClientConfirmationStatus' AND s.StatusDescriptionENG = N'New'

	DECLARE @StatusesForOrders NVARCHAR(MAX)

	/* MBA-902: this excluded 'Executed', a status that does not exist in dbo.Statuses - so it
	   excluded nothing and finished orders stayed on every working screen. The status it meant is
	   75 Finished (הסתיים); 'Executed' was presumably its earlier name and the rename never
	   reached here.
	   A finished order now leaves the working screens and appears on the calibration history page,
	   which asks for exactly the statuses the others drop. */
	DECLARE @FinishedOrderStatus NVARCHAR(50) = N'Finished'

	SELECT @StatusesForOrders=STRING_AGG(s.StatusId,',')
	FROM [dbo].[Statuses] as s
	JOIN [dbo].[StatusesCategories] as sc ON s.StatusCategoryId = sc.StatusCategoryId
	WHERE sc.StatusDescriptionENG='OrderStatus'
	  AND (  (@Page =  N'calibration-history' AND s.StatusDescriptionENG =  @FinishedOrderStatus)
	      OR (@Page <> N'calibration-history' AND s.StatusDescriptionENG <> @FinishedOrderStatus)
	      OR @Page IS NULL)

	DROP TABLE IF EXISTS #OrderNumbers
	CREATE TABLE #OrderNumbers
	(
	[OrderWorkPlanId] INT
	)
	INSERT #OrderNumbers([OrderWorkPlanId])	
	SELECT DISTINCT wp.[OrderWorkPlanId] 
	FROM STRING_SPLIT(@OrderNumber,',') as sp
	JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderNumber = sp.value
	WHERE wp.IsCancelled = 0 

	IF @ExcludeRejectedOrders = 1
	BEGIN
		DECLARE @ClientConfirmationStatus NVARCHAR(MAX)

		SELECT @ClientConfirmationStatus=STRING_AGG(s.StatusId,',')
		FROM [dbo].[Statuses] as s
		JOIN [dbo].[StatusesCategories] as sc ON s.StatusCategoryId = sc.StatusCategoryId
		WHERE sc.StatusDescriptionENG='ClientConfirmationStatus' AND s.StatusDescriptionENG = 'Rejected'
	END

	-------------------------------------------------------------------------
	-- Pre-calculate metrics that use STRING_AGG into temp tables
	-------------------------------------------------------------------------

	-- 1. Main Category Names
	DROP TABLE IF EXISTS #MainCatNames;
	CREATE TABLE #MainCatNames (
		OrderWorkPlanId INT,
		MainCategoryName NVARCHAR(400) COLLATE Latin1_General_100_CI_AI_SC
	);
	INSERT INTO #MainCatNames (OrderWorkPlanId, MainCategoryName)
	SELECT maincat.OrderWorkPlanId, STRING_AGG(maincat.MainCategoryName,',') as MainCategoryName
	FROM (
		SELECT DISTINCT wp.OrderWorkPlanId, mcf.MainCategoryName 
		FROM [dbo].[OrderWorkPlans] as wp  
		JOIN [dbo].[OrderDetails] as od ON wp.OrderWorkPlanId = od.OrderWorkPlanId
		JOIN [dbo].[MainCategories] as mcf ON od.MainCategoryId = mcf.ID
	) as maincat
	GROUP BY maincat.OrderWorkPlanId;

	CREATE UNIQUE CLUSTERED INDEX UC_IDX_MainCatNames ON #MainCatNames(OrderWorkPlanId)

	-- 2. Cars and Placement Dates
	DROP TABLE IF EXISTS #CarsAndPlacement;
	CREATE TABLE #CarsAndPlacement (
		OrderWorkPlanId INT,
		Cars NVARCHAR(400) COLLATE Latin1_General_100_CI_AI_SC,
		/* MBA: the EARLIEST assignment date, not a list.
		   An order can run over several days, so CarsToOrder holds one row per day. This used to
		   be a STRING_AGG of all of them - "2026-06-03 00:00:00,2026-06-09 00:00:00,2026-05-14
		   00:00:00", unsorted - which no caller could parse and which made MAX() below compare
		   strings rather than dates. Per product: an order that spans days is dated by its first
		   day. Kept NVARCHAR, and the shape is one element of the old list, so nothing that reads
		   this column has to change. */
		PlacementDate NVARCHAR(19) COLLATE Latin1_General_100_CI_AI_SC
	);
	IF @DateFrom IS NOT NULL AND @DateTo IS NOT NULL AND @Page <> N'external-orders'
	BEGIN
		INSERT INTO #CarsAndPlacement (OrderWorkPlanId, Cars, PlacementDate)
		SELECT co.OrderWorkPlanId, STRING_AGG(CAST(co.CarId as NVARCHAR(MAX)),','), CONVERT(NVARCHAR(19), MIN(co.AssignDate), 120)
		FROM [dbo].[CarsToOrder] as co 
		WHERE co.IsDeleted = 0 AND co.[AssignDate] >= @DateFrom AND co.[AssignDate] <= @DateTo
		GROUP BY co.OrderWorkPlanId;
	END
	ELSE IF @DateFrom IS NOT NULL AND @DateTo IS NOT NULL AND @Page = N'external-orders'
	BEGIN
		/* MBA-1046: the work diary files an order under PlacementDate, so for a multi-day order
		   it must be the first car day INSIDE the week, not the order's first day overall: an
		   order running 11.11 and 18.11 was in the week of 18.11 but placed on 11.11, outside
		   the grid. For a calibrator it is the first car-day in the week that THEY are on (the
		   filter's FirstCarDay), not another car's day. Cars still lists every car of the order. */
		INSERT INTO #CarsAndPlacement (OrderWorkPlanId, Cars, PlacementDate)
		SELECT co.OrderWorkPlanId, STRING_AGG(CAST(co.CarId as NVARCHAR(MAX)),','),
		       CONVERT(NVARCHAR(19), COALESCE(CAST(MIN(f.FirstCarDay) AS DATETIME2(0)),
		                                      MIN(CASE WHEN co.[AssignDate] >= @DateFrom AND co.[AssignDate] <= @DateTo THEN co.AssignDate END),
		                                      MIN(co.AssignDate)), 120)
		FROM [dbo].[CarsToOrder] as co
		LEFT JOIN #FilterExternalOrdersForCalibrator as f ON f.OrderWorkPlanId = co.OrderWorkPlanId
		WHERE co.IsDeleted = 0
		GROUP BY co.OrderWorkPlanId;
	END
	ELSE
	BEGIN
		INSERT INTO #CarsAndPlacement (OrderWorkPlanId, Cars, PlacementDate)
		SELECT co.OrderWorkPlanId, STRING_AGG(CAST(co.CarId as NVARCHAR(MAX)),','), CONVERT(NVARCHAR(19), MIN(co.AssignDate), 120)
		FROM [dbo].[CarsToOrder] as co 
		WHERE co.IsDeleted = 0
		GROUP BY co.OrderWorkPlanId;
	END
	CREATE UNIQUE CLUSTERED INDEX UC_IDX_CarsAndPlacement ON #CarsAndPlacement(OrderWorkPlanId)

	-- 3. Calibrators
	DROP TABLE IF EXISTS #WorkPlanCalibrators;
	CREATE TABLE #WorkPlanCalibrators (
		OrderWorkPlanId INT,
		Calibrators NVARCHAR(800) COLLATE Latin1_General_100_CI_AI_SC,
		-- The intake number the coordinator types into the approval dialog, which
		-- dbo.AssignMbaReportNumberForOrder writes onto CalibratorsToWorkPlan. It carries no slash;
		-- the calibrator adds the per-device part later, onto OrderDetailsItems.MbaReportNumber.
		-- MIN is safe: no work plan on STAGE holds more than one distinct value.
		CoordinatorMabaNumber NVARCHAR(100) COLLATE Latin1_General_100_CI_AI_SC
	);
	INSERT INTO #WorkPlanCalibrators (OrderWorkPlanId, Calibrators, CoordinatorMabaNumber)
	SELECT cwp.OrderWorkPlanId, STRING_AGG(CONCAT(u.FirstName,' ',u.LastName),',') as Calibrators,
	       MIN(NULLIF(LTRIM(RTRIM(cwp.OrderDetailsMbaReportNumber)),'')) as CoordinatorMabaNumber
	FROM [dbo].[CalibratorsToWorkPlan] as cwp
	JOIN [dbo].[Users] as u ON cwp.CalibratorId = u.ID
	WHERE cwp.IsDeleted = 0
	GROUP BY cwp.OrderWorkPlanId;
	
	CREATE UNIQUE CLUSTERED INDEX UC_IDX_WorkPlanCalibrators ON #WorkPlanCalibrators(OrderWorkPlanId)


	-- 4. Equipment
	DROP TABLE IF EXISTS #WorkPlanEquipment;
	CREATE TABLE #WorkPlanEquipment (
		OrderWorkPlanId INT,
		EquipmentIds NVARCHAR(800) COLLATE Latin1_General_100_CI_AI_SC,
		EquipmentNames NVARCHAR(800) COLLATE Latin1_General_100_CI_AI_SC
	);
	/* MBA-1111 (header item 8): each device once per order. Since equipment is saved per car-day,
	   a device on three days has three live rows, and the list used to name it three times.
	   Ordered by the device's FIRST row on the order, deleted rows included (PR #155 review): a
	   device moved from no car onto a car-day gets a new, higher row id (its no-car row is
	   soft-deleted), so ordering by live rows alone reshuffled the list after an ordinary save.
	   MBA-1120 (header item 9): STRING_AGG skips NULL, so a device with no Description was in
	   EquipmentIds but not in EquipmentNames, and every name after it sat next to the wrong id.
	   A missing name is listed as its MABA number, else '-', so both lists have the same length. */
	INSERT INTO #WorkPlanEquipment (OrderWorkPlanId, EquipmentIds, EquipmentNames)
	SELECT d.OrderWorkPlanId,
	       STRING_AGG(CAST(d.MeasurementDeviceId AS NVARCHAR(MAX)),', ') WITHIN GROUP (ORDER BY d.FirstRowId) as EquipmentIds,
	       STRING_AGG(COALESCE(NULLIF(LTRIM(RTRIM(d.Description)),N''),
	                           NULLIF(LTRIM(RTRIM(d.MabaID)),N''), N'-'),', ') WITHIN GROUP (ORDER BY d.FirstRowId) as EquipmentNames
	FROM (
		SELECT coh.OrderWorkPlanId, coh.MeasurementDeviceId, ce.Description, ce.MabaID,
		       MIN(coh.MeasurementDevicesToOrderHeadersId) AS FirstRowId   -- when the device was first added, live or not
		FROM [dbo].[MeasurementDevicesToOrderHeaders] as coh
		JOIN [dbo].[MeasurementDevices] as ce ON coh.MeasurementDeviceId = ce.ID AND ce.IsDeleted = 0
		GROUP BY coh.OrderWorkPlanId, coh.MeasurementDeviceId, ce.Description, ce.MabaID
		HAVING MAX(IIF(coh.IsDeleted = 0, 1, 0)) = 1                       -- listed only while it has a live row
	) as d
	GROUP BY d.OrderWorkPlanId;

	CREATE UNIQUE CLUSTERED INDEX UC_IDX_WorkPlanEquipment ON #WorkPlanEquipment(OrderWorkPlanId)

DECLARE @sql NVARCHAR(MAX) =
CONCAT(
'SELECT
		wp.[OrderNumber],
        MAX(co.[PlacementDate]) AS [CalibDate], -- one row per work plan, so this is the earliest assignment; see #CarsAndPlacement
		wp.[CustomerId] as [CustomerId], 
		wp.[OrderWorkPlanId],
        c.[CustomerName] as [ClientName],
        /* One row per order, not one per site. The address of an order is the site address when any
           of its detail lines carries a CustomerSiteId, and the customer address otherwise.
           Grouping by this expression rather than aggregating it split any order whose lines were
           partly sited and partly not: LA26102918 came back as two rows identical in 32 of 34
           columns, differing only in Location and CustomerPackingExists. Measured on STAGE: its two
           detail lines are one on CustomerSiteId 333 (בנימינה) and one with no site. */
        COALESCE(
            MAX(IIF(css.CustomerSiteId IS NOT NULL,CONCAT_WS('', '',css.CustomerSiteAddress,css.CustomerSiteState,css.CustomerSiteZIP),NULL)),
            MAX(CONCAT_WS('', '',c.CustomerAddress, c.CustomerCity))
        ) as [Location],
        wp.[WorkPlanOpenDate] as [WorkPlanOpenDate],
        co.[Cars],
        coh.EquipmentIds,
		coh.EquipmentNames,
		cwp.Calibrators,
		cwp.CoordinatorMabaNumber,
        wp.Notes as Notes,
		MIN(mcat.[MainCategoryName]) as MainCategory,
		wp.[IsCancelled],
		MAX(CAST(od.CustomerPackingExists as TINYINT)) as CustomerPackingExists,
		MAX(itm.ExpectedReturnDate) as ExpectedReturnDate,
		MAX(itm.ActualReturnDate) as ActualReturnDate,
		(SELECT MIN(i9.MbaReportNumber) FROM [dbo].[OrderDetailsItems] as i9 JOIN [dbo].[OrderDetails] as od9 ON od9.OrderDetailId = i9.OrderDetailId WHERE od9.OrderWorkPlanId = wp.[OrderWorkPlanId] AND ISNULL(od9.IsDeleted,0) = 0 AND ISNULL(i9.IsDeleted,0) = 0 AND i9.MbaReportNumber LIKE ''[0-9][0-9][0-9][0-9][0-9][0-9][0-9]/%'') as CalibratorMabaNumber, 
		/* Whether this customer has anyone worth calling, so the card can say so without opening
		   the tab. An EXISTS rather than a join: dbo.GetMabaContactInfoByOrder cross-joins
		   OrderDetails with CustomerContacts and returns 188 rows for a 4-line order.
		   A phone of ''0'' is a placeholder in these columns and is not someone you can call. */
		CAST(CASE WHEN EXISTS (
			SELECT 1 FROM [dbo].[CustomerContacts] AS ccx
			WHERE ccx.CustomerId = wp.CustomerId AND ISNULL(ccx.IsDeleted,0) = 0
			  AND (NULLIF(LTRIM(RTRIM(ISNULL(ccx.CustomerContactEmail,''''))),'''') IS NOT NULL
			    OR NULLIF(LTRIM(RTRIM(ISNULL(ccx.CustomerContactPhone,''''))),'''') NOT IN ('''',''0''))
		) THEN 1 ELSE 0 END AS BIT) as HasContactInfo,
		/* MBA-902: the delivery note. Priority calls it ShippingDoc and it is what the packing
		   screen means by its order-number column - the values are D26009347, D26009342 and the
		   like. 2,353 of the 3,838 items carry one and every single one starts with D. An order can
		   be shipped on more than one note, so they are listed rather than reduced to the first.
		   STRING_AGG over a DISTINCT subquery rather than FOR XML: the XML data type methods need
		   particular SET options and fail on a connection that does not have them. */
		(SELECT STRING_AGG(sd.ShippingDoc, N'', '')
		   FROM (SELECT DISTINCT i8.ShippingDoc
		           FROM [dbo].[OrderDetailsItems] as i8
		           JOIN [dbo].[OrderDetails] as od8 ON od8.OrderDetailId = i8.OrderDetailId
		          WHERE od8.OrderWorkPlanId = wp.[OrderWorkPlanId]
		            AND ISNULL(od8.IsDeleted,0) = 0 AND ISNULL(i8.IsDeleted,0) = 0
		            AND NULLIF(LTRIM(RTRIM(i8.ShippingDoc)), '''') IS NOT NULL) as sd) as ShippingDoc, 
		/* MBA-907: the notes a coordinator or validator wrote on this order. The column shows the
		   latest and the count; the popup calls dbo.GetOrderNotes for the thread. */
		(SELECT TOP 1 n.NoteText FROM dbo.OrderNote AS n
		  WHERE n.OrderWorkPlanId = wp.[OrderWorkPlanId] AND n.IsDeleted = 0
		  ORDER BY n.CreatedDate DESC, n.OrderNoteId DESC) as LatestOrderNote,
		(SELECT COUNT(*) FROM dbo.OrderNote AS n
		  WHERE n.OrderWorkPlanId = wp.[OrderWorkPlanId] AND n.IsDeleted = 0) as OrderNotesCount, /* MBA-902: a correlated subquery, not an aggregate over itm. The report number belongs to the ORDER, and aggregating over itm would only see the items the validator status filter let through - on STAGE that is 1 order out of 49 instead of 6, because 3,470 of the 3,471 items carrying a real report number have no calibration status at all. */  
	    COALESCE(MAX(clst.StatusDescriptionENG), @ClientConfirmationStatusDefault, N'''') as ClientConfirmationStatus, /* MBA-1121 review: '''' as before, when the New status is missing */
		MAX(wp.ShipTypeDesc) AS ShipTypeDesc,
		MAX(c.ReportRequired) AS PrintedReport,
		MAX(wp.CreatedDate) AS ReceivingDate,
		MAX(wpstat.StatusDescriptionENG) AS WorkPlanStatus,
		MAX(wp.CustomerComment) as CustomerComment,
		-- MBA-792: הנחיות לביצוע — Priority ORDERSTEXT, NEGATIVE-ORD side, served from the local cache.
		-- The positive-ORD side is the printed order document (mostly boilerplate) and is NOT this.
		(SELECT ci.InstructionsText   -- plain text; raw HTML is available via GetOrderInstructionsByOrder
		   FROM dbo.CrmOrderInstructions ci WHERE ci.ORD = wp.OrderSourceId) as OrderInstructions,
		MAX(co.[PlacementDate]) AS [PlacementDate],
		MIN(boxcnt.BoxesCount) as BoxesCount,
		COUNT(1) OVER(PARTITION BY 1 ORDER BY wp.[OrderNumber] ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) as ItemsCount
    FROM [dbo].[OrderWorkPlans] as wp'
	,IIF(@FilterExternalOrdersForCalibrator = 1,' JOIN #FilterExternalOrdersForCalibrator as filo ON wp.OrderWorkPlanId = filo.OrderWorkPlanId ',' ')
	,IIF(@AssignedCalibratorsIds IS NOT NULL,' JOIN #AssignedCalibrators as ac ON wp.OrderWorkPlanId = ac.OrderWorkPlanId ',' ')
	,IIF(@EquipmentIds IS NOT NULL,' JOIN #EquipmentId as eid ON wp.OrderWorkPlanId = eid.OrderWorkPlanId ',' ')
	,IIF(@CarsIds IS NOT NULL,' JOIN #CarsIds as cid ON wp.OrderWorkPlanId = cid.OrderWorkPlanId ',' ')
	,IIF(@OrderNumber IS NOT NULL,' JOIN #OrderNumbers as ordnf ON wp.OrderWorkPlanId = ordnf.OrderWorkPlanId ',' ')
	,IIF(@FilterByClient = 1,' JOIN #ClientCustomerIds as ccid ON wp.CustomerId = ccid.CustomerId ',' ')
	,'JOIN [dbo].[OrderDetails] as od ON wp.OrderWorkPlanId = od.OrderWorkPlanId
	  LEFT JOIN [dbo].[OrderDetailsItems] as itm ON itm.OrderDetailId = od.OrderDetailId
	  LEFT JOIN [dbo].[Customers] as c ON wp.[CustomerId] = c.[CustomerId]
	  LEFT JOIN [dbo].[Statuses] as wpstat ON wp.[OrderOverallStatusId] = wpstat.[StatusId]
	  LEFT JOIN [dbo].[Statuses] as clst ON wp.[ClientConfirmationStatusId] = clst.[StatusId]
	  LEFT JOIN [dbo].[MainCategories] as mcf ON od.MainCategoryId	= mcf.ID
	  LEFT JOIN [dbo].[CalibratorsToWorkPlan] as ctwp ON ctwp.[OrderWorkPlanId] = wp.[OrderWorkPlanId] AND ctwp.[CalibratorId] = ',@LoggedInUserId,' AND ctwp.IsDeleted = 0
	  LEFT JOIN [dbo].[CalibratorsToWorkPlan] as ctwpdef ON ctwpdef.[OrderWorkPlanId] = wp.[OrderWorkPlanId] AND ctwpdef.IsDeleted = 0
	  LEFT JOIN [dbo].[SecondaryCategories] as scf ON od.SecondaryCategoryId = scf.ID
	  LEFT JOIN [dbo].[CustomerSites] as css ON css.CustomerSiteId = od.CustomerSiteId
	'
	 ,IIF(@MainCategory IS NOT NULL,' JOIN #MainCategory as mainc ON od.MainCategoryId = mainc.ID ',' ')
	 ,IIF(@SecondCategory IS NOT NULL,' JOIN #SecondCategory as secc ON od.SecondaryCategoryId = secc.ID ',' ')
	,'LEFT JOIN #MainCatNames as mcat ON wp.OrderWorkPlanId = mcat.OrderWorkPlanId
	'
	,CASE WHEN @DateFrom IS NOT NULL AND @DateTo IS NOT NULL AND @Page <> N'external-orders' THEN '' ELSE 'LEFT' END
	,'
	JOIN #CarsAndPlacement as co ON wp.OrderWorkPlanId = co.OrderWorkPlanId
	LEFT JOIN #WorkPlanCalibrators as cwp ON wp.OrderWorkPlanId = cwp.OrderWorkPlanId
	LEFT JOIN #WorkPlanEquipment as coh ON wp.OrderWorkPlanId = coh.OrderWorkPlanId
	OUTER APPLY
	(
	SELECT COUNT(DISTINCT pb.PackingBoxId) as BoxesCount
	FROM [dbo].[PackingBox] as pb
	LEFT JOIN [dbo].[PackingBoxToOrderDetailsItems] as itm ON pb.PackingBoxId = itm.PackingBoxId
	LEFT JOIN [dbo].[OrderDetailsItems] as oi ON itm.OrderDetailsItemId = oi.OrderDetailsItemId
	LEFT JOIN [dbo].[OrderDetails] as od ON oi.OrderDetailId = od.OrderDetailId
	WHERE od.OrderWorkPlanId = wp.OrderWorkPlanId AND pb.IsDeleted = 0 AND itm.IsDeleted = 0 
	GROUP BY od.OrderWorkPlanId
	) as boxcnt 
	WHERE wp.OrderOverallStatusId IN(',@StatusesForOrders,') '
	/* MBA-927: every caller but SuperAdmin; @SourceId is never NULL here for them (51271 above) */
	,CASE WHEN @IsSuperAdmin = 0 THEN ' AND wp.SourceId = '+CAST(@SourceId AS NVARCHAR(50))  ELSE ' ' END
	,CASE WHEN @ExcludeRejectedOrders = 1 THEN ' AND COALESCE(wp.ClientConfirmationStatusId,0) NOT IN ('+@ClientConfirmationStatus+') 'ELSE ' ' END
	/* MBA-1121 (header item 10a/b): the values below are bound by sys.sp_executesql at the end;
	   only their names are in the SQL text. */
	,CASE WHEN @ClientName IS NOT NULL THEN ' AND c.CustomerName LIKE N''%'' + @ClientName + N''%'' ' ELSE ' ' END
--	,CASE WHEN @Date IS NOT NULL AND  @Date > '1900-01-01' THEN ' AND wp.AssigmentDate = '''+CAST(@Date as NVARCHAR(MAX)) +''' 'ELSE ' ' END
	,CASE WHEN @Location  IS NOT NULL THEN ' AND IIF(css.CustomerSiteId IS NOT NULL,CONCAT_WS('', '',css.CustomerSiteAddress,css.CustomerSiteState,css.CustomerSiteZIP), CONCAT_WS('', '',c.CustomerAddress, c.CustomerCity)) LIKE N''%'' + @Location + N''%'' ' ELSE ' ' END
	,CASE WHEN @ProductType IS NOT NULL THEN ' AND od.PartName LIKE N''%'' + @ProductType + N''%'' ' ELSE ' ' END
	,CASE WHEN @ProducedIn IS NOT NULL THEN ' AND itm.OrdersDeviceManufacturer LIKE N''%'' + @ProducedIn + N''%'' ' ELSE ' ' END
	,CASE WHEN @DeviceModel IS NOT NULL THEN ' AND itm.DeviceModel LIKE N''%'' + @DeviceModel + N''%'' ' ELSE ' ' END
	,CASE WHEN @DeviceNumber IS NOT NULL THEN ' AND itm.SerialNumber LIKE N''%'' + @DeviceNumber + N''%'' ' ELSE ' ' END
	,CASE WHEN @DeviceManufacturer IS NOT NULL THEN ' AND itm.OrdersDeviceManufacturer LIKE N''%'' + @DeviceManufacturer + N''%'' ' ELSE ' ' END
    ,CASE WHEN @GlobalSearch IS NOT NULL THEN ' AND CONCAT(cwp.[Calibrators],mcf.[MainCategoryName],c.[CustomerCity],c.[CustomerName],scf.[SecondaryCategoryName],wp.[OrderNumber],c.[CustomerCode],wp.[CustomerId]) LIKE N''%'' + @GlobalSearch + N''%'' ' ELSE ' ' END
	,CASE WHEN @WorkPlanOpenDate IS NOT NULL THEN ' AND wp.WorkPlanOpenDate = @WorkPlanOpenDate ' ELSE ' ' END
	,CASE WHEN @Notes IS NOT NULL THEN ' AND wp.Notes LIKE N''%'' + @Notes + N''%'' ' ELSE ' ' END
	,CASE WHEN @ExtIntFilter IS NOT NULL THEN ' AND od.IsInHouse='+CAST(@ExtIntFilter as NVARCHAR(MAX))+' 'ELSE ' ' END
	/* MBA: what the coordinator screen is allowed to show.
	   Recent work, plus anything confirmed that was scheduled in the last week - so an older
	   order still on the road does not vanish off the screen. Scheduling is manual, so most
	   orders carry no assignment at all and are matched by the first leg alone.
	   The second leg matches if ANY of a multi-day order's days falls in the window.
	   MBA-1020: the window is counted in Israel calendar days (@Today), not from the server's clock.
	   Both dates are calendar dates, so "< now" became "<= today" and ">= now - 7 days" became
	   "> today - 7": the same days as before. */
	,CASE WHEN @Page = N'coordinator-orders'
	      THEN ' AND ( wp.WorkPlanOpenDate > DATEADD(month,-3,@Today)
	                OR EXISTS (SELECT 1
	                             FROM dbo.CarsToOrder AS cf
	                             JOIN dbo.Statuses    AS sf ON sf.StatusId = wp.ClientConfirmationStatusId
	                            WHERE cf.OrderWorkPlanId = wp.OrderWorkPlanId
	                              AND cf.IsDeleted = 0
	                              AND sf.StatusDescriptionENG = ''Confirmed''
	                              AND cf.AssignDate <= @Today
	                              AND cf.AssignDate >  DATEADD(day,-7,@Today)) ) '
	      ELSE ' ' END
	/* MBA-902: a device reaches the validator once its report exists. */
	,CASE WHEN @Page IN (N'internal-validator',N'external-validator',N'validator-orders')
	      THEN ' AND itm.MbaReportNumber LIKE ''[0-9][0-9][0-9][0-9][0-9][0-9][0-9]/%'' ' ELSE ' ' END
	,'GROUP BY 
	wp.[CustomerId],
	wp.[OrderNumber],
	wp.[OrderWorkPlanId],
	c.[CustomerName],
	wp.[WorkPlanOpenDate],
	co.[Cars],
    coh.EquipmentIds,
	coh.EquipmentNames,
	cwp.Calibrators,
	cwp.CoordinatorMabaNumber,
	wp.Notes,
	wp.[IsCancelled],
	wp.OrderSourceId '
  ,  'ORDER BY ' , @OrderBy , CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END , @TieBreak , ' OFFSET ',(@PageNumber -1) * @RowsOfPage,' ROWS FETCH NEXT ', @RowsOfPage ,'ROWS ONLY OPTION(RECOMPILE); ')
PRINT LEN(@sql)
PRINT CAST(@sql as VARCHAR(MAX))
DECLARE @Today DATE = dbo.fnIsraelToday();  /* MBA-1020: the coordinator window, in Israel days */
EXEC sys.sp_executesql @sql,
	N'@ClientName NVARCHAR(255), @Location NVARCHAR(100), @ProductType NVARCHAR(100),
	  @ProducedIn NVARCHAR(255), @DeviceModel NVARCHAR(100), @DeviceNumber NVARCHAR(20),
	  @DeviceManufacturer NVARCHAR(255), @GlobalSearch NVARCHAR(200), @Notes NVARCHAR(255),
	  @WorkPlanOpenDate DATETIME2(0), @ClientConfirmationStatusDefault NVARCHAR(50), @Today DATE',
	@ClientName = @ClientName, @Location = @Location, @ProductType = @ProductType,
	@ProducedIn = @ProducedIn, @DeviceModel = @DeviceModel, @DeviceNumber = @DeviceNumber,
	@DeviceManufacturer = @DeviceManufacturer, @GlobalSearch = @GlobalSearch, @Notes = @Notes,
	@WorkPlanOpenDate = @WorkPlanOpenDate, @ClientConfirmationStatusDefault = @ClientConfirmationStatusDefault,
	@Today = @Today;

END