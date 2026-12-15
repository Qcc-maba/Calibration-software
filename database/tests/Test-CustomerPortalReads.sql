/*
    Tests for the customer-portal read procedures                                      MBA-1014
        every read procedure the app's customer router calls, plus dbo.GetCustomerSites
    ---------------------------------------------------------------------------------------------
    The write procedures' ownership checks are covered by Test-CustomerPortalRequest.sql and
    Test-AssignCustomerContactsSitesData.sql. This file covers the reads: a portal caller must get
    back only rows of the customers in dbo.GetPortalCustomerIds(caller), and an address that is not
    a live portal identity must get nothing.

    Run against a database where the procedures and dbo.GetPortalCustomerIds are deployed.
    Anything other than 'PASS' in Result is a failure; 'SKIP' says why the case could not run.

    Every case runs in its own transaction and is rolled back. Two kinds of case write anything:
    the inactive-contact case sets IsActive = 0 on the contact rows of one address, and every
    GetCustomerUpcommingCalibrationInfo case inserts up to three dbo.CalibratorsToWorkPlan rows
    (see @OwnOrder below). Both last only as long as their transaction; the pattern is kept for
    every case so the file can never leave a trace. Results are kept in a
    table variable, which a rollback does not touch; a temp table's rows do not survive it, so
    each case counts what it needs before it rolls back.

    The result tables below take tempdb's collation (Hebrew_CI_AS on STAGE), the database's own is
    Latin1_General_100_CI_AI_SC. Where a check compares one with a table of the database it says
    COLLATE DATABASE_DEFAULT on the result side.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
    No address is printed; the output names cases, not people.

    A local copy made by Copy-CalibratorStageLocal.ps1 scrambles every contact to an address of its
    own, so no address there serves two customers and @Me is not found: most cases then SKIP and
    the fixture row FAILs. Run it against STAGE, or share one address between two customers'
    contacts in the local copy first.

        @Me         an active address whose portal set holds live items under two customers,
                     preferring a set that also has a site and a report
        @OwnItem     a live item of a customer in @Me's set
        @ForeignItem a live item of a customer outside it - live by every filter the procedures
                     apply, so an empty result can only come from the ownership check
        @Inactive    an active address of somebody else, outside @Me's set, preferring one whose
                     customers have a site and a report; the inactive case deactivates all of its
                     contact rows inside the transaction. STAGE has no address whose rows are all
                     inactive (2026-11-02), so the case makes one rather than SKIP. Each procedure
                     is first run for it while still active, as a control: the 0 rows after
                     deactivating it mean something only where there were rows before.
        @InactiveItem, @InactiveOrder
                     a live item and an open order of @Inactive's set, so that the device-detail
                     and upcoming-visit controls have something of its own to show
        @Staff       an MBA user (dbo.Users) who is not a customer contact and is mapped to no
                     customer. Users.CustomerId is the documented staff path of GetCustomerProfile,
                     GetCustomerSupportData, GetCustomerSites and GetCustomerContacts - a user
                     carrying one is meant to see that customer - so it is left out here. That
                     path cannot be reached from the portal: dbo.CreateCustomerPortalOtp signs in
                     only addresses found in dbo.CustomerContacts or Priority's PHONEBOOK, never
                     in dbo.Users, so a staff-only address never gets a customer session.
        @Unknown     an address that exists nowhere
        @OwnOrder, @ForeignOrder, @Calibrator
                     an open order of the set, one of another customer, and a calibrator. STAGE has
                     no calibrator visit dated today or later (2026-11-02), so the upcoming-visit
                     cases book them inside their transaction: one on @OwnOrder in two days, an
                     earlier one on @ForeignOrder tomorrow, and one on @InactiveOrder in three
                     days. Only the first may reach @Me, only the last @Inactive.

    Cases
        R1  @Unknown, @Staff and @Inactive get no rows from every procedure. For @Inactive the
            row also shows what it got while active; with nothing then, the case is a SKIP.
        R2  every row @Me gets maps back to a customer of the set: through the customer or item id
            where the result has one, otherwise through the order number, the report path, the
            calibrator assignment or the serial + customer name it carries.
        R3  GetCustomerDeviceDetail: @ForeignDevice gives 0 rows, @OwnDevice gives 1.
        R4  GetCustomerCalibrationReports: no report of another customer, and every reportPath
            points at the item's own order - getCustomerReportUrl presigns exactly that path.
        R5  GetCustomerSites: no site of another customer, mapped through the site id itself -
            createPortalRequest accepts a site only if it is in this list.
        R6  GetCustomerDashboardData: the search text is searched for, not executed.
        R7  MBA-996: a hidden device leaves the list and the detail; a device typed in for the set
            is listed as not registered with no visit and opens; another customer's is in neither.
        R8  MBA-1063: GetCustomerDashboardData still works when its query passes 4000 characters.
        R9  MBA-1086: dbo.fnCustomerDevices returns exactly dbo.vwCustomerDevices' rows, as many and
            none doubled, for every customer, and GetCustomerDeviceList answers within 5 s for @Me
            and for the busiest customer a portal address reaches.

    MBA-996 (2026-11-15): the device list and detail return dbo.CustomerDevices ids, so their R2
    check maps id to a device of the set and latestOrderDetailsItemId to an item of the set; the
    reports' customerDeviceId must be a device of the set. R3 asks the detail by device id.
    Device fixtures (@OwnDevice, @ForeignDevice, @InactiveDevice) are devices dbo.vwCustomerDevices
    shows; the file needs phase 1 of MBA-996 deployed and the register loaded.

    The two *FromPriority procedures read Priority over the linked server, for the set's primary
    customer only (IsPrimary in dbo.GetPortalCustomerIds), so their R2 check maps rows to that
    customer's documents. When Priority does not answer, the R2 case is a SKIP.
    GetCustomerQuotesFromPriority fills a temp table with INSERT ... EXEC of its own, and SQL
    Server does not allow that inside the harness's INSERT ... EXEC (error 8164), so its R2 rows
    cannot be captured from T-SQL and the case reports SKIP. Its R1 cases do run: for those
    callers it returns before reaching that statement. The same 8164 serves as @Inactive's
    control there - while active it gets as far as reading Priority.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* a failing procedure must not take the harness down with it */

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(100),
                    Expected NVARCHAR(80), Actual NVARCHAR(80), Result NVARCHAR(80));

/* One table per procedure, in the shape of its result set */
DROP TABLE IF EXISTS #Dash;
CREATE TABLE #Dash (DeviceStatus NVARCHAR(400), CalibratioinDate DATETIME2, NextCalibrationDate DATETIME2,
                    CalibratioinLocation NVARCHAR(20), DeviceDescription NVARCHAR(400), SerialNumber NVARCHAR(200),
                    ActualReturnDate DATETIME2, CalibratorId INT, CalibratorFirstName NVARCHAR(100),
                    CalibratorLastName NVARCHAR(100), CalibratorPhoneNumber NVARCHAR(50), CalibratorAssigmentDate DATETIME2,
                    CustomerName NVARCHAR(400), OverallDevicesCount INT, ExpiredevicesCount INT, CalibratedDevicesCount INT,
                    DevicesWaitingForCalibrationCount INT, ItemsCount INT);
DROP TABLE IF EXISTS #Up;
CREATE TABLE #Up (FirstName NVARCHAR(50), LastName NVARCHAR(50), Email NVARCHAR(50), Phone NVARCHAR(20),
                  AssigmentDate DATETIME2(0));
DROP TABLE IF EXISTS #Sup;
CREATE TABLE #Sup (FirstName NVARCHAR(50), LastName NVARCHAR(50), Email NVARCHAR(50), Phone NVARCHAR(20));
DROP TABLE IF EXISTS #Prof;
CREATE TABLE #Prof (CustomerId INT, SiteNumber NVARCHAR(50), MainSiteName NVARCHAR(50), MainSiteNameENG NVARCHAR(48),
                    AccountName NVARCHAR(50), AccountNameENG NVARCHAR(48), ReportLanguage NVARCHAR(2),
                    SiteAddress NVARCHAR(132), SiteAddressENG NVARCHAR(122), SitePhone NVARCHAR(50),
                    ReportRequired NVARCHAR(50), ShippingMethod NVARCHAR(50), SignatureAmount TINYINT,
                    SubSitesCount INT, RelatedCompaniesCount INT);
DROP TABLE IF EXISTS #Ship;
CREATE TABLE #Ship (id INT, orderNumber NVARCHAR(20), mbaReportNumber NVARCHAR(100), serialNumber NVARCHAR(50),
                    deviceDescription NVARCHAR(100), deviceManufacturer NVARCHAR(100), deviceModel NVARCHAR(100),
                    sku NVARCHAR(100), site NVARCHAR(50), shippingMethod NVARCHAR(100), shippingDoc NVARCHAR(30),
                    shippingAddress NVARCHAR(150), receivingDate VARCHAR(10), calibrationDate VARCHAR(10),
                    expectedReturnDate VARCHAR(10), deliveryDate VARCHAR(10), status NVARCHAR(402), statusLabel NVARCHAR(255));
DROP TABLE IF EXISTS #Site;
CREATE TABLE #Site (CustomerId INT, CustomerName NVARCHAR(50), CustomerSiteId INT, CustomerSiteAddress NVARCHAR(80),
                    CustomerSiteState NVARCHAR(40), CustomerSiteZIP NVARCHAR(10), CustomerSitePhone NVARCHAR(30),
                    CustomerSiteDescription NVARCHAR(50), CustomerSiteCode INT, CreateDate DATETIME2(0),
                    UpdatedDate DATETIME2(0), UpdateUserID INT, SourceId TINYINT, SourceName NVARCHAR(100),
                    CustomerSiteAddressENG NVARCHAR(80), CustomerSiteStateENG NVARCHAR(40),
                    CustomerSiteDescriptionENG NVARCHAR(50), IsDeleted BIT);
DROP TABLE IF EXISTS #Cont;
CREATE TABLE #Cont (CustomerContactId INT, CustomerId INT, CustomerName NVARCHAR(50), CustomerContactName NVARCHAR(400),
                    CustomerContactPersonRole NVARCHAR(400), CustomerContactPhone NVARCHAR(50),
                    CustomerContactAdditionalPhoneNumber NVARCHAR(50), CustomerContactEmail NVARCHAR(50),
                    SourceId TINYINT, SourceName NVARCHAR(100), CustomerSiteId INT, IsDeleted BIT);
DROP TABLE IF EXISTS #Req;
CREATE TABLE #Req (status NVARCHAR(402), quoteNumber NVARCHAR(20), deviceCount INT, expectedCalibrationDate VARCHAR(10),
                   calibrationLocation VARCHAR(8), price DECIMAL(18,2), note NVARCHAR(255), customerName NVARCHAR(50));
DROP TABLE IF EXISTS #Inv;
CREATE TABLE #Inv (invoiceNumber NVARCHAR(50), invoiceDate VARCHAR(10), totalPrice FLOAT, balance FLOAT, isPaid BIT,
                   documentType NVARCHAR(100), isReceipt BIT, documentKey NVARCHAR(400), hasDocument BIT);
DROP TABLE IF EXISTS #Quo;
CREATE TABLE #Quo (quoteNumber NVARCHAR(50), quoteDate VARCHAR(10), validUntil VARCHAR(10), totalPrice FLOAT,
                   finalPrice FLOAT, discount FLOAT, statusCode NVARCHAR(50));
DROP TABLE IF EXISTS #Dev;
CREATE TABLE #Dev (id INT, deviceStatus NVARCHAR(402), lastCalibration VARCHAR(10), nextCalibration VARCHAR(10),
                   serialNumber NVARCHAR(200), calibrationLocation NVARCHAR(20), deviceDescription NVARCHAR(400),
                   deviceManufacturer NVARCHAR(400), deviceModel NVARCHAR(400), sku NVARCHAR(400),
                   shippingMethod NVARCHAR(400), lastReport NVARCHAR(100), customerName NVARCHAR(400),
                   latestOrderDetailsItemId INT, isRegistered BIT, visitCount INT);
DROP TABLE IF EXISTS #Rep;
CREATE TABLE #Rep (id INT, orderNumber NVARCHAR(20), reportPath NVARCHAR(59), mbaReportNumber NVARCHAR(100),
                   serialNumber NVARCHAR(50), deviceDescription NVARCHAR(100), deviceManufacturer NVARCHAR(100),
                   deviceModel NVARCHAR(100), calibrationDate VARCHAR(10), reportStatus NVARCHAR(402),
                   reportStatusHeb NVARCHAR(255), customerName NVARCHAR(50), customerDeviceId INT);
DROP TABLE IF EXISTS #Det;
CREATE TABLE #Det (id INT, deviceStatus NVARCHAR(402), deviceStatusHeb NVARCHAR(255), lastCalibration VARCHAR(10),
                   nextCalibration VARCHAR(10), serialNumber NVARCHAR(50), sku NVARCHAR(100),
                   additionalDeviceNumber NVARCHAR(100), calibrationLocation NVARCHAR(5), deviceDescription NVARCHAR(100),
                   deviceManufacturer NVARCHAR(100), deviceModel NVARCHAR(100), mainCategory NVARCHAR(50),
                   secondaryCategory NVARCHAR(50), accuracy TINYINT, measurementUnit NVARCHAR(50),
                   productLocation NVARCHAR(50), siteAddress NVARCHAR(100), shippingMethod NVARCHAR(100),
                   orderNumber NVARCHAR(20), lastReport NVARCHAR(100), calibratorFullName NVARCHAR(101),
                   calibratorPhone NVARCHAR(20), customerName NVARCHAR(50), calibrationDate VARCHAR(10),
                   calibrationSpecification NVARCHAR(50), calibrationMethod NVARCHAR(100), referenceDocument NVARCHAR(50),
                   tolerance DECIMAL(18,6), resolution DECIMAL(18,6), requiredProbability TINYINT,
                   visualCheck NVARCHAR(200), reportLanguage NVARCHAR(50), calibrationComment NVARCHAR(1000),
                   measurementUnitLong NVARCHAR(100), latestOrderDetailsItemId INT, isRegistered BIT,
                   visitCount INT);

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Me NVARCHAR(100), @Inactive NVARCHAR(100), @Staff NVARCHAR(100),
        @Unknown NVARCHAR(100) = N'nobody.mba1014@example.invalid',
        @OwnItem INT, @ForeignItem INT, @ForeignReportItem INT, @ForeignSite INT,
        @OwnOrder INT, @ForeignOrder INT, @Calibrator INT, @InactiveItem INT, @InactiveOrder INT,
        @OwnDevice INT, @ForeignDevice INT, @InactiveDevice INT, @ForeignCustomer INT;

/* live = what the device screens show: nothing cancelled or deleted at any level */
DROP TABLE IF EXISTS #Live;
SELECT wp.CustomerId, it.OrderDetailsItemId AS ItemId, it.MbaReportNumber
INTO #Live
FROM dbo.OrderWorkPlans AS wp
INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId
INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId
WHERE wp.IsCancelled = 0
  AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
  AND ISNULL(it.IsDeleted, 0) = 0 AND ISNULL(it.IsCancelled, 0) = 0;

/* candidates for @Me: active addresses that are a contact of two customers with live items,
   expanded to their portal set */
DROP TABLE IF EXISTS #CandSet;
WITH cand AS
(
    SELECT LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) AS Email
    FROM dbo.CustomerContacts AS cc
    WHERE cc.IsDeleted = 0 AND cc.IsActive = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
      AND cc.CustomerId IN (SELECT CustomerId FROM #Live)
    GROUP BY LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
    HAVING COUNT(DISTINCT cc.CustomerId) >= 2
)
SELECT cand.Email, mine.CustomerId
INTO #CandSet
FROM cand
CROSS APPLY dbo.GetPortalCustomerIds(cand.Email) AS mine;

/* what each candidate customer would let R2-R5 actually look at */
DROP TABLE IF EXISTS #CustFlags;
SELECT c.CustomerId,
       CASE WHEN EXISTS (SELECT 1 FROM #Live AS l WHERE l.CustomerId = c.CustomerId) THEN 1 ELSE 0 END AS HasLive,
       CASE WHEN EXISTS (SELECT 1 FROM dbo.CustomerSites AS cs
                         WHERE cs.CustomerId = c.CustomerId AND ISNULL(cs.IsDeleted, 0) = 0) THEN 1 ELSE 0 END AS HasSite,
       CASE WHEN EXISTS (SELECT 1 FROM #Live AS l
                         WHERE l.CustomerId = c.CustomerId AND LEN(l.MbaReportNumber) > 0) THEN 1 ELSE 0 END AS HasReport
INTO #CustFlags
FROM (SELECT DISTINCT CustomerId FROM #CandSet) AS c;

SELECT TOP (1) @Me = s.Email
FROM #CandSet AS s
INNER JOIN #CustFlags AS f ON f.CustomerId = s.CustomerId
GROUP BY s.Email
HAVING SUM(f.HasLive) >= 2
ORDER BY MAX(f.HasSite) DESC, MAX(f.HasReport) DESC, COUNT(*), s.Email;

/* @Me's set, its items and its orders - what every R2 check maps a row back to. Items are taken
   without the live filters: an item of the set is the caller's whatever its state. */
DROP TABLE IF EXISTS #Mine;
SELECT CustomerId, IsPrimary INTO #Mine FROM dbo.GetPortalCustomerIds(@Me);

DROP TABLE IF EXISTS #MineItems;
SELECT it.OrderDetailsItemId AS ItemId, c.CustomerName, it.SerialNumber, it.MbaReportNumber, wp.OrderNumber
INTO #MineItems
FROM #Mine AS m
INNER JOIN dbo.OrderWorkPlans    AS wp ON wp.CustomerId      = m.CustomerId
INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId
INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId
LEFT JOIN dbo.Customers          AS c  ON c.CustomerId       = m.CustomerId;

/* MBA-996: the set's devices, whatever their state - what the device ids returned map back to */
DROP TABLE IF EXISTS #MineDevices;
SELECT d.CustomerDeviceID
INTO #MineDevices
FROM #Mine AS m
INNER JOIN dbo.CustomerDevices AS d ON d.CustomerId = m.CustomerId;

DROP TABLE IF EXISTS #MineOrders;
SELECT DISTINCT wp.OrderNumber
INTO #MineOrders
FROM #Mine AS m
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.CustomerId = m.CustomerId
WHERE wp.OrderNumber IS NOT NULL;

SELECT TOP (1) @OwnItem = l.ItemId
FROM #Live AS l
WHERE l.CustomerId IN (SELECT CustomerId FROM #Mine)
ORDER BY l.ItemId;

SELECT TOP (1) @ForeignItem = l.ItemId
FROM #Live AS l
WHERE l.CustomerId NOT IN (SELECT CustomerId FROM #Mine)
ORDER BY l.ItemId;

/* a report of another customer whose number no item of the set also carries */
SELECT TOP (1) @ForeignReportItem = l.ItemId
FROM #Live AS l
WHERE l.CustomerId NOT IN (SELECT CustomerId FROM #Mine)
  AND LEN(l.MbaReportNumber) > 0
  AND NOT EXISTS (SELECT 1 FROM #MineItems AS m WHERE m.MbaReportNumber = l.MbaReportNumber)
ORDER BY l.ItemId;

/* devices the view shows: the caller's own, one of another customer, one of @Inactive's set below */
SELECT TOP (1) @OwnDevice = v.CustomerDeviceID
FROM dbo.vwCustomerDevices AS v
WHERE v.CustomerId IN (SELECT CustomerId FROM #Mine) AND v.VisitCount > 0
ORDER BY v.CustomerDeviceID;

SELECT TOP (1) @ForeignDevice = v.CustomerDeviceID, @ForeignCustomer = v.CustomerId
FROM dbo.vwCustomerDevices AS v
WHERE v.CustomerId NOT IN (SELECT CustomerId FROM #Mine) AND v.VisitCount > 0
ORDER BY v.CustomerDeviceID;

SELECT TOP (1) @OwnOrder = wp.OrderWorkPlanId
FROM dbo.OrderWorkPlans AS wp
WHERE wp.CustomerId IN (SELECT CustomerId FROM #Mine) AND wp.IsCancelled = 0
ORDER BY wp.OrderWorkPlanId;

SELECT TOP (1) @ForeignOrder = wp.OrderWorkPlanId
FROM dbo.OrderWorkPlans AS wp
WHERE wp.CustomerId NOT IN (SELECT CustomerId FROM #Mine) AND wp.IsCancelled = 0
ORDER BY wp.OrderWorkPlanId;

SELECT TOP (1) @Calibrator = u.ID
FROM dbo.Users AS u
WHERE u.Email LIKE N'%_@_%'
  AND EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ctwp WHERE ctwp.CalibratorId = u.ID)
ORDER BY u.ID;

SELECT TOP (1) @ForeignSite = cs.CustomerSiteId
FROM dbo.CustomerSites AS cs
WHERE cs.CustomerId NOT IN (SELECT CustomerId FROM #Mine) AND ISNULL(cs.IsDeleted, 0) = 0
ORDER BY cs.CustomerSiteId;

/* somebody else's active address with live items, outside @Me's set, and no staff account: once
   deactivated, no path in any procedure may resolve it. One whose customer has a site and a
   report gives the controls the most to show. */
SELECT TOP (1) @Inactive = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
FROM dbo.CustomerContacts AS cc
WHERE cc.IsDeleted = 0 AND cc.IsActive = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
  AND cc.CustomerId IN (SELECT CustomerId FROM #Live)
  AND cc.CustomerId NOT IN (SELECT CustomerId FROM #Mine)
  AND LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) <> ISNULL(@Me, N'')
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS u
                  WHERE LOWER(LTRIM(RTRIM(u.Email))) = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))))
/* MBA-996: first, an address whose customer has a device the device screens show, so the list and
   detail controls have something to lose when it is deactivated */
ORDER BY CASE WHEN EXISTS (SELECT 1 FROM dbo.vwCustomerDevices AS v WHERE v.CustomerId = cc.CustomerId) THEN 0 ELSE 1 END,
         CASE WHEN EXISTS (SELECT 1 FROM dbo.CustomerSites AS cs
                           WHERE cs.CustomerId = cc.CustomerId AND ISNULL(cs.IsDeleted, 0) = 0) THEN 0 ELSE 1 END,
         CASE WHEN EXISTS (SELECT 1 FROM #Live AS l
                           WHERE l.CustomerId = cc.CustomerId AND LEN(l.MbaReportNumber) > 0) THEN 0 ELSE 1 END,
         LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)));

SELECT TOP (1) @InactiveItem = l.ItemId
FROM #Live AS l
WHERE l.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Inactive))
ORDER BY l.ItemId;

SELECT TOP (1) @InactiveDevice = v.CustomerDeviceID
FROM dbo.vwCustomerDevices AS v
WHERE v.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Inactive))
ORDER BY v.CustomerDeviceID;

SELECT TOP (1) @InactiveOrder = wp.OrderWorkPlanId
FROM dbo.OrderWorkPlans AS wp
WHERE wp.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Inactive)) AND wp.IsCancelled = 0
ORDER BY wp.OrderWorkPlanId;

SELECT TOP (1) @Staff = LOWER(LTRIM(RTRIM(u.Email)))
FROM dbo.Users AS u
WHERE u.Email LIKE N'%_@_%' AND u.CustomerId IS NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.CustomerContacts AS cc
                  WHERE LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) = LOWER(LTRIM(RTRIM(u.Email))))
ORDER BY u.ID;

/* Priority: the invoice and quote numbers of the set's primary customer - the only one the
   *FromPriority procedures read - straight from Priority. A row of another set customer is then
   as wrong as one from outside the set. If the linked server does not answer, those R2 cases SKIP. */
DECLARE @PriorityUp BIT = 0, @Custs NVARCHAR(MAX), @Sql NVARCHAR(MAX);
DROP TABLE IF EXISTS #MineInvoices;
CREATE TABLE #MineInvoices (DocNo NVARCHAR(50));
DROP TABLE IF EXISTS #MineQuotes;
CREATE TABLE #MineQuotes (DocNo NVARCHAR(50));

SELECT @Custs = STRING_AGG(CAST(TRY_CONVERT(INT, c.CustomerIdFromSource) AS NVARCHAR(20)), N',')
FROM dbo.Customers AS c
INNER JOIN #Mine AS m ON m.CustomerId = c.CustomerId AND m.IsPrimary = 1
WHERE TRY_CONVERT(INT, c.CustomerIdFromSource) IS NOT NULL;

BEGIN TRY
    SET @Sql = CONCAT(N'SELECT IVNUM FROM OPENQUERY([31.168.173.93], ''SELECT IVNUM FROM amaba.dbo.INVOICES WHERE CUST IN (',
                      ISNULL(@Custs, N'-1'), N')'')');
    INSERT #MineInvoices EXEC (@Sql);
    SET @Sql = CONCAT(N'SELECT CPROFNUM FROM OPENQUERY([31.168.173.93], ''SELECT CPROFNUM FROM amaba.dbo.CPROF WHERE CUST IN (',
                      ISNULL(@Custs, N'-1'), N')'')');
    INSERT #MineQuotes EXEC (@Sql);
    SET @PriorityUp = 1;
END TRY
BEGIN CATCH
    SET @PriorityUp = 0;
END CATCH;

INSERT @Out SELECT N'0 fixtures', N'@Me with live items under two customers of its set, @OwnItem, @ForeignItem',
       N'found', IIF(@Me IS NULL OR @OwnItem IS NULL OR @ForeignItem IS NULL, N'missing', N'found'),
       IIF(@Me IS NULL OR @OwnItem IS NULL OR @ForeignItem IS NULL, N'FAIL - nothing below can run', N'PASS');
INSERT @Out SELECT N'0 fixtures', N'Priority linked server answers', N'yes',
       IIF(@PriorityUp = 1, N'yes', N'no'), IIF(@PriorityUp = 1, N'PASS', N'SKIP - *FromPriority R2 cases skip');

DECLARE @N INT, @M INT, @Bad INT, @Err INT, @Msg NVARCHAR(4000);


/* =============================================================================================
   R1 and R2 - every procedure, every caller

   One row per procedure. OwnershipCheck is run for @Me only: it sets @Bad to the number of
   returned rows that cannot be traced to a customer of the set, by whatever the result carries.
   Setup, when present, runs first inside the same transaction, for every caller.
   ============================================================================================= */
DECLARE @Procs TABLE (Seq INT IDENTITY, ProcName SYSNAME, Tmp SYSNAME, Extra NVARCHAR(200),
                      NeedsPriority BIT, OwnershipCheck NVARCHAR(MAX), Setup NVARCHAR(MAX));
INSERT @Procs (ProcName, Tmp, Extra, NeedsPriority, OwnershipCheck) VALUES
/* no id in the result: a row is the caller's if a set customer of that name holds that serial */
(N'GetCustomerDashboardData', N'#Dash', N', @RowsOfPage = 100000', 0,
 N'SELECT @Bad = COUNT(*) FROM #Dash AS r WHERE NOT EXISTS (SELECT 1 FROM #MineItems AS m
     WHERE EXISTS (SELECT m.CustomerName, m.SerialNumber INTERSECT
                   SELECT r.CustomerName COLLATE DATABASE_DEFAULT, r.SerialNumber COLLATE DATABASE_DEFAULT));'),
/* a calibrator and a date: there must be such an assignment on an order of the set */
(N'GetCustomerUpcommingCalibrationInfo', N'#Up', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Up AS r WHERE NOT EXISTS (SELECT 1 FROM dbo.CalibratorsToWorkPlan AS ctwp
     INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = ctwp.OrderWorkPlanId
     INNER JOIN #Mine AS m ON m.CustomerId = wp.CustomerId
     INNER JOIN dbo.Users AS u ON u.ID = ctwp.CalibratorId
     WHERE ctwp.IsDeleted = 0 AND ctwp.AssigmentDate = r.AssigmentDate
       AND EXISTS (SELECT u.Email INTERSECT SELECT r.Email COLLATE DATABASE_DEFAULT));'),
/* one employee: the support contact of a customer in the set */
(N'GetCustomerSupportData', N'#Sup', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Sup AS r WHERE NOT EXISTS (SELECT 1 FROM dbo.Customers AS c
     INNER JOIN #Mine AS m ON m.CustomerId = c.CustomerId
     INNER JOIN dbo.Users AS u ON u.ID = c.CustomerSupportContactId
     WHERE EXISTS (SELECT u.Email, u.FirstName, u.LastName INTERSECT
                   SELECT r.Email COLLATE DATABASE_DEFAULT, r.FirstName COLLATE DATABASE_DEFAULT,
                          r.LastName COLLATE DATABASE_DEFAULT));'),
(N'GetCustomerProfile', N'#Prof', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Prof AS r WHERE NOT EXISTS (SELECT 1 FROM #Mine AS m WHERE m.CustomerId = r.CustomerId);'),
(N'GetCustomerShipments', N'#Ship', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Ship AS r WHERE NOT EXISTS (SELECT 1 FROM #MineItems AS m WHERE m.ItemId = r.id);'),
(N'GetCustomerSites', N'#Site', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Site AS r WHERE NOT EXISTS (SELECT 1 FROM #Mine AS m WHERE m.CustomerId = r.CustomerId);'),
/* through the contact id, not the CustomerId column the procedure chose to return */
(N'GetCustomerContacts', N'#Cont', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Cont AS r WHERE NOT EXISTS (SELECT 1 FROM dbo.CustomerContacts AS cc
     INNER JOIN #Mine AS m ON m.CustomerId = cc.CustomerId WHERE cc.CustomerContactId = r.CustomerContactId);'),
/* quoteNumber is the order number; no order number is shared by two customers */
(N'GetCustomerRequests', N'#Req', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Req AS r WHERE NOT EXISTS (SELECT 1 FROM #MineOrders AS o WHERE o.OrderNumber = r.quoteNumber COLLATE DATABASE_DEFAULT);'),
(N'GetCustomerInvoicesFromPriority', N'#Inv', N'', 1,
 N'SELECT @Bad = COUNT(*) FROM #Inv AS r WHERE NOT EXISTS (SELECT 1 FROM #MineInvoices AS d WHERE d.DocNo = r.invoiceNumber);'),
(N'GetCustomerQuotesFromPriority', N'#Quo', N'', 1,
 N'SELECT @Bad = COUNT(*) FROM #Quo AS r WHERE NOT EXISTS (SELECT 1 FROM #MineQuotes AS d WHERE d.DocNo = r.quoteNumber);'),
/* MBA-996: id is a device of the set, and the visit it names is an item of the set */
(N'GetCustomerDeviceList', N'#Dev', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Dev AS r WHERE NOT EXISTS (SELECT 1 FROM #MineDevices AS m WHERE m.CustomerDeviceID = r.id)
     OR (r.latestOrderDetailsItemId IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM #MineItems AS m WHERE m.ItemId = r.latestOrderDetailsItemId));'),
(N'GetCustomerCalibrationReports', N'#Rep', N'', 0,
 N'SELECT @Bad = COUNT(*) FROM #Rep AS r WHERE NOT EXISTS (SELECT 1 FROM #MineItems AS m WHERE m.ItemId = r.id)
     OR (r.customerDeviceId IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM #MineDevices AS m WHERE m.CustomerDeviceID = r.customerDeviceId));'),
/* @Device is @Me's own device, and @InactiveDevice for @Inactive; the other callers ask for @Me's */
(N'GetCustomerDeviceDetail', N'#Det', N', @CustomerDeviceId = @Device', 0,
 N'SELECT @Bad = COUNT(*) FROM #Det AS r WHERE NOT EXISTS (SELECT 1 FROM #MineDevices AS m WHERE m.CustomerDeviceID = r.id)
     OR (r.latestOrderDetailsItemId IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM #MineItems AS m WHERE m.ItemId = r.latestOrderDetailsItemId));');

/* the card shows the nearest visit, so a foreign visit booked earlier than the caller's own is the
   one that would surface if the scope leaked */
UPDATE @Procs SET Setup =
 N'IF @OwnOrder IS NOT NULL AND @ForeignOrder IS NOT NULL AND @Calibrator IS NOT NULL
       INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate)
       VALUES (@OwnOrder,     @Calibrator, DATEADD(DAY, 2, CAST(GETDATE() AS DATE))),
              (@ForeignOrder, @Calibrator, DATEADD(DAY, 1, CAST(GETDATE() AS DATE)));
   IF @InactiveOrder IS NOT NULL AND @Calibrator IS NOT NULL
       INSERT dbo.CalibratorsToWorkPlan (OrderWorkPlanId, CalibratorId, AssigmentDate)
       VALUES (@InactiveOrder, @Calibrator, DATEADD(DAY, 3, CAST(GETDATE() AS DATE))); '
WHERE ProcName = N'GetCustomerUpcommingCalibrationInfo';

DECLARE @Callers TABLE (K INT IDENTITY, Kind NVARCHAR(20), Email NVARCHAR(100), Deactivate BIT);
INSERT @Callers (Kind, Email, Deactivate) VALUES
    (N'unknown address', @Unknown, 0),
    (N'staff-only user', @Staff, 0),
    (N'inactive contact', @Inactive, 1),
    (N'@Me', @Me, 0);

DECLARE @p INT = 1, @c INT, @Proc SYSNAME, @Tmp SYSNAME, @Extra NVARCHAR(200), @NeedsPriority BIT,
        @Check NVARCHAR(MAX), @Setup NVARCHAR(MAX), @Kind NVARCHAR(20), @Who NVARCHAR(100), @Deactivate BIT,
        @Test NVARCHAR(100), @Item INT, @Device INT, @NActive INT, @ErrActive INT, @Control NVARCHAR(40),
        @Params NVARCHAR(400) = N'@Who NVARCHAR(100), @Item INT, @Device INT, @OwnOrder INT, @ForeignOrder INT,
                                  @InactiveOrder INT, @Calibrator INT, @N INT OUTPUT, @Bad INT OUTPUT';

WHILE @p <= (SELECT COUNT(*) FROM @Procs)
BEGIN
    SELECT @Proc = ProcName, @Tmp = Tmp, @Extra = Extra, @NeedsPriority = NeedsPriority,
           @Check = OwnershipCheck, @Setup = Setup
    FROM @Procs WHERE Seq = @p;

    SET @c = 1;
    WHILE @c <= (SELECT COUNT(*) FROM @Callers)
    BEGIN
        SELECT @Kind = Kind, @Who = Email, @Deactivate = Deactivate FROM @Callers WHERE K = @c;
        SET @Test = CONCAT(@Proc, N' - ', @Kind);

        IF @Who IS NULL
            INSERT @Out SELECT IIF(@Kind = N'@Me', N'R2 own set', N'R1 refuse'), @Test, N'-', N'-',
                   CONCAT(N'SKIP - no ', @Kind, N' in the data');
        ELSE IF @Kind = N'@Me' AND @NeedsPriority = 1 AND @PriorityUp = 0
            INSERT @Out SELECT N'R2 own set', @Test, N'0 foreign', N'-', N'SKIP - Priority not reachable';
        ELSE
        BEGIN
            SELECT @N = NULL, @Bad = NULL, @Err = NULL, @Msg = NULL, @NActive = NULL, @ErrActive = NULL;
            SET @Item = IIF(@Deactivate = 1, @InactiveItem, @OwnItem);
            SET @Device = IIF(@Deactivate = 1, @InactiveDevice, @OwnDevice);
            SET @Sql = CONCAT(@Setup,
                              N'TRUNCATE TABLE ', @Tmp, N'; ',
                              N'INSERT ', @Tmp, N' EXEC dbo.', @Proc, N' @LoggedInUserEmail = @Who', @Extra, N'; ',
                              N'SELECT @N = COUNT(*) FROM ', @Tmp, N'; ',
                              IIF(@Kind = N'@Me', @Check, N''));

            /* control: the same call while @Inactive is still active */
            IF @Deactivate = 1
            BEGIN
                BEGIN TRY
                    BEGIN TRAN;
                    EXEC sp_executesql @Sql, @Params,
                         @Who, @Item, @Device, @OwnOrder, @ForeignOrder, @InactiveOrder, @Calibrator, @NActive OUTPUT, @Bad OUTPUT;
                    ROLLBACK;
                END TRY
                BEGIN CATCH
                    SET @ErrActive = ERROR_NUMBER();
                    IF @@TRANCOUNT > 0 ROLLBACK;
                END CATCH;
            END;

            BEGIN TRY
                BEGIN TRAN;
                IF @Deactivate = 1
                    UPDATE dbo.CustomerContacts SET IsActive = 0
                    WHERE IsDeleted = 0 AND LOWER(LTRIM(RTRIM(CustomerContactEmail))) = @Who;
                EXEC sp_executesql @Sql, @Params,
                     @Who, @Item, @Device, @OwnOrder, @ForeignOrder, @InactiveOrder, @Calibrator, @N OUTPUT, @Bad OUTPUT;
                ROLLBACK;
            END TRY
            BEGIN CATCH
                SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
                IF @@TRANCOUNT > 0 ROLLBACK;
            END CATCH;

            /* 8164 while active means the call got as far as reading Priority */
            SET @Control = CASE WHEN @ErrActive = 8164         THEN N'reached Priority'
                                WHEN @ErrActive IS NOT NULL    THEN CONCAT(N'error ', @ErrActive)
                                ELSE CONCAT(@NActive, N' rows') END;

            IF @Deactivate = 1
                INSERT @Out SELECT N'R1 refuse', @Test, N'0 rows (> 0 while active)',
                       IIF(@Err IS NULL, CONCAT(@N, N' rows (', @Control, N' while active)'),
                           LEFT(CONCAT(@Err, N' ', @Msg), 80)),
                       CASE WHEN @Err IS NOT NULL OR @N > 0               THEN N'FAIL'
                            WHEN @ErrActive = 8164 OR @NActive > 0        THEN N'PASS'
                            WHEN @NeedsPriority = 1 AND @PriorityUp = 0   THEN N'SKIP - Priority not reachable'
                            WHEN @ErrActive IS NOT NULL                   THEN N'FAIL - control errored'
                            ELSE N'SKIP - @Inactive sees nothing here even while active' END;
            ELSE IF @Kind <> N'@Me'
                INSERT @Out SELECT N'R1 refuse', @Test, N'0 rows',
                       IIF(@Err IS NULL, CONCAT(@N, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
                       IIF(@Err IS NULL AND @N = 0, N'PASS', N'FAIL');
            ELSE
                INSERT @Out SELECT N'R2 own set', @Test, N'0 foreign',
                       IIF(@Err IS NULL, CONCAT(@Bad, N' foreign of ', @N, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
                       CASE WHEN @Err = 8164 THEN N'SKIP - proc nests INSERT EXEC (8164), rows not capturable'
                            WHEN @Err IS NOT NULL THEN N'FAIL'
                            WHEN @Bad > 0         THEN N'FAIL'
                            WHEN @N = 0           THEN N'SKIP - @Me gets no rows here'
                            ELSE N'PASS' END;
        END;
        SET @c += 1;
    END;
    SET @p += 1;
END;


/* =============================================================================================
   R3 - GetCustomerDeviceDetail answers for the caller's own device only (MBA-996: by device id)
   ============================================================================================= */
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @ForeignDevice;
    SELECT @N = COUNT(*) FROM #Det;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @OwnDevice;
    SELECT @M = COUNT(*) FROM #Det WHERE id = @OwnDevice;
    ROLLBACK;
    /* with no caller or no foreign device the 0 below would prove nothing */
    INSERT @Out SELECT N'R3 detail', N'another customer''s shown device -> 0 rows', N'0 rows',
           CONCAT(@N, N' rows'),
           CASE WHEN @Me IS NULL OR @ForeignDevice IS NULL THEN N'SKIP - fixture missing'
                WHEN @N = 0 THEN N'PASS' ELSE N'FAIL' END;
    INSERT @Out SELECT N'R3 detail', N'own shown device -> exactly that device', N'1 row',
           CONCAT(@M, N' rows'),
           CASE WHEN @OwnDevice IS NULL THEN N'SKIP - fixture missing'
                WHEN @M = 1 THEN N'PASS' ELSE N'FAIL' END;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'R3 detail', N'own / foreign item', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;


/* =============================================================================================
   R4 - GetCustomerCalibrationReports: getCustomerReportUrl presigns the reportPath of the row
   whose id it was given, so every path must be the item's own, under its own order
   ============================================================================================= */
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #Rep;
    INSERT #Rep EXEC dbo.GetCustomerCalibrationReports @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*),
           /* MBA-1030: a report with an issued update serves that version - its own report-u<N>.pdf under its
              own order, with the matching uN number; otherwise report.pdf and the base number */
           @Bad = SUM(CASE WHEN m.ItemId IS NULL THEN 1
                           WHEN r.reportPath COLLATE DATABASE_DEFAULT
                                = CONCAT(N'orders/', m.OrderNumber, N'/reports/', m.ItemId, N'/report.pdf')
                                AND r.mbaReportNumber COLLATE DATABASE_DEFAULT = m.MbaReportNumber THEN 0
                           WHEN r.reportPath COLLATE DATABASE_DEFAULT
                                LIKE CONCAT(N'orders/', m.OrderNumber, N'/reports/', m.ItemId, N'/report-u%.pdf')
                                AND r.mbaReportNumber COLLATE DATABASE_DEFAULT
                                    = CONCAT(m.MbaReportNumber, N'u',
                                             REPLACE(REPLACE(r.reportPath COLLATE DATABASE_DEFAULT,
                                                             CONCAT(N'orders/', m.OrderNumber, N'/reports/', m.ItemId, N'/report-u'), N''),
                                                     N'.pdf', N'')) THEN 0
                           ELSE 1 END)
    FROM #Rep AS r
    LEFT JOIN #MineItems AS m ON m.ItemId = r.id;
    SELECT @M = COUNT(*) FROM #Rep WHERE id = @ForeignReportItem;
    ROLLBACK;
    INSERT @Out SELECT N'R4 reports', N'every report is a set item''s, path under its own order', N'0 wrong',
           CONCAT(ISNULL(@Bad, 0), N' wrong of ', @N, N' rows'),
           CASE WHEN @Bad > 0 THEN N'FAIL' WHEN @N = 0 THEN N'SKIP - @Me has no reports' ELSE N'PASS' END;
    INSERT @Out SELECT N'R4 reports', N'another customer''s report is not listed', N'0 rows',
           IIF(@ForeignReportItem IS NULL, N'-', CONCAT(@M, N' rows')),
           CASE WHEN @Me IS NULL THEN N'SKIP - fixture missing'
                WHEN @ForeignReportItem IS NULL THEN N'SKIP - no foreign report in the data'
                WHEN @M = 0 THEN N'PASS' ELSE N'FAIL' END;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'R4 reports', N'report list', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;


/* =============================================================================================
   R5 - GetCustomerSites: createPortalRequest accepts a site only if it is in this list, so each
   site id is mapped through dbo.CustomerSites itself, not through the CustomerId column returned
   ============================================================================================= */
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #Site;
    INSERT #Site EXEC dbo.GetCustomerSites @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*) FROM #Site;
    SELECT @Bad = COUNT(*) FROM #Site AS r
    WHERE NOT EXISTS (SELECT 1 FROM dbo.CustomerSites AS cs
                      INNER JOIN #Mine AS m ON m.CustomerId = cs.CustomerId
                      WHERE cs.CustomerSiteId = r.CustomerSiteId);
    SELECT @M = COUNT(*) FROM #Site WHERE CustomerSiteId = @ForeignSite;
    ROLLBACK;
    INSERT @Out SELECT N'R5 sites', N'every site id belongs to a customer of the set', N'0 foreign',
           CONCAT(@Bad, N' foreign of ', @N, N' rows'),
           CASE WHEN @Bad > 0 THEN N'FAIL' WHEN @N = 0 THEN N'SKIP - @Me has no sites' ELSE N'PASS' END;
    INSERT @Out SELECT N'R5 sites', N'another customer''s site is not listed', N'0 rows',
           IIF(@ForeignSite IS NULL, N'-', CONCAT(@M, N' rows')),
           CASE WHEN @Me IS NULL THEN N'SKIP - fixture missing'
                WHEN @ForeignSite IS NULL THEN N'SKIP - no foreign site in the data'
                WHEN @M = 0 THEN N'PASS' ELSE N'FAIL' END;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'R5 sites', N'site list', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;


/* =============================================================================================
   R6 - GetCustomerDashboardData builds its query as text, and @GlobalSearch is the dashboard's
   search box. A search containing an apostrophe (O'Brien) must be searched for - no device
   matches, so 0 rows - and not end up as part of the statement.
   ============================================================================================= */
SELECT @N = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #Dash;
    INSERT #Dash EXEC dbo.GetCustomerDashboardData @LoggedInUserEmail = @Me, @RowsOfPage = 100000,
        @GlobalSearch = N'mba1014 O''Brien';
    SELECT @N = COUNT(*) FROM #Dash;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'R6 search', N'search text with an apostrophe is searched for, not executed', N'0 rows, no error',
       IIF(@Err IS NULL, CONCAT(@N, N' rows'), LEFT(CONCAT(N'error ', @Err, N': ', @Msg), 80)),
       CASE WHEN @Me IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 0 THEN N'PASS' ELSE N'FAIL' END;


/* =============================================================================================
   R7 - MBA-996: what the device screens show is dbo.vwCustomerDevices' decision
     a. a device the customer hid (IsDeleted = 1) leaves the list and the detail
     b. a device typed in for a customer of the set appears in the list as not registered, with no
        visit, and opens in the detail
     c. a device typed in for another customer appears in neither
   Each runs in its own transaction; the typed rows carry the marker 'MBA996T-'.
   ============================================================================================= */
DECLARE @Typed INT, @TypedForeign INT, @OwnCust INT;
SELECT @OwnCust = CustomerId FROM dbo.CustomerDevices WHERE CustomerDeviceID = @OwnDevice;

/* a */
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.CustomerDevices SET IsDeleted = 1 WHERE CustomerDeviceID = @OwnDevice;
    TRUNCATE TABLE #Dev;
    INSERT #Dev EXEC dbo.GetCustomerDeviceList @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*) FROM #Dev WHERE id = @OwnDevice;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @OwnDevice;
    SELECT @M = COUNT(*) FROM #Det;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'R7 devices', N'a hidden device is in neither the list nor the detail', N'0 + 0 rows',
       IIF(@Err IS NULL, CONCAT(@N, N' + ', @M, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
       CASE WHEN @OwnDevice IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 0 AND @M = 0 THEN N'PASS' ELSE N'FAIL' END;

/* b */
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber, Model)
    VALUES (@OwnCust, N'MBA996T-typed-own', N'MBA996T-model');
    SET @Typed = SCOPE_IDENTITY();
    TRUNCATE TABLE #Dev;
    INSERT #Dev EXEC dbo.GetCustomerDeviceList @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*) FROM #Dev
    WHERE id = @Typed AND isRegistered = 0 AND visitCount = 0 AND latestOrderDetailsItemId IS NULL
      AND lastCalibration IS NULL AND lastReport IS NULL;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @Typed;
    SELECT @M = COUNT(*) FROM #Det WHERE id = @Typed AND deviceModel = N'MBA996T-model';
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'R7 devices', N'a typed device of the set: listed unregistered, no visit; detail opens', N'1 + 1 rows',
       IIF(@Err IS NULL, CONCAT(@N, N' + ', @M, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
       CASE WHEN @OwnCust IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 1 AND @M = 1 THEN N'PASS' ELSE N'FAIL' END;

/* c */
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber)
    VALUES (@ForeignCustomer, N'MBA996T-typed-foreign');
    SET @TypedForeign = SCOPE_IDENTITY();
    TRUNCATE TABLE #Dev;
    INSERT #Dev EXEC dbo.GetCustomerDeviceList @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*) FROM #Dev WHERE id = @TypedForeign;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @TypedForeign;
    SELECT @M = COUNT(*) FROM #Det;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'R7 devices', N'another customer''s typed device is in neither', N'0 + 0 rows',
       IIF(@Err IS NULL, CONCAT(@N, N' + ', @M, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
       CASE WHEN @ForeignCustomer IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 0 AND @M = 0 THEN N'PASS' ELSE N'FAIL' END;


/* d - a device added in the portal stays listed once Priority registers it and the refresh claims it,
       before any visit (review of PR #60, r4588791119). The claim is simulated with the refresh's
       session flag; SERN 2147483000 is not a Priority number. */
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber, AddedInPortal)
    VALUES (@OwnCust, N'MBA996T-typed-claimed', 1);
    SET @Typed = SCOPE_IDENTITY();
    EXEC sys.sp_set_session_context N'CustomerDevices.Writer', N'PriorityRefresh';
    UPDATE dbo.CustomerDevices SET SERN = 2147483000 WHERE CustomerDeviceID = @Typed;
    EXEC sys.sp_set_session_context N'CustomerDevices.Writer', NULL;
    TRUNCATE TABLE #Dev;
    INSERT #Dev EXEC dbo.GetCustomerDeviceList @LoggedInUserEmail = @Me;
    SELECT @N = COUNT(*) FROM #Dev WHERE id = @Typed AND isRegistered = 1 AND visitCount = 0;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @Typed;
    SELECT @M = COUNT(*) FROM #Det WHERE id = @Typed;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
EXEC sys.sp_set_session_context N'CustomerDevices.Writer', NULL;
INSERT @Out SELECT N'R7 devices', N'a portal-added device, registered since, no visit: still listed and opens', N'1 + 1 rows',
       IIF(@Err IS NULL, CONCAT(@N, N' + ', @M, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
       CASE WHEN @OwnCust IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 1 AND @M = 1 THEN N'PASS' ELSE N'FAIL' END;

/* e - what the customer set wins over the latest visit in the detail (PR #60 review, r4588791454):
       location, report language and the categories of a calibrated device */
SELECT @N = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.CustomerDevices SET DeviceLocation = N'MBA996T-loc', ReportLanguage = N'MBA996T-lang'
    WHERE CustomerDeviceID = @OwnDevice;
    TRUNCATE TABLE #Det;
    INSERT #Det EXEC dbo.GetCustomerDeviceDetail @LoggedInUserEmail = @Me, @CustomerDeviceId = @OwnDevice;
    SELECT @N = COUNT(*) FROM #Det
    WHERE id = @OwnDevice AND productLocation = N'MBA996T-loc' AND reportLanguage = N'MBA996T-lang'
      AND latestOrderDetailsItemId IS NOT NULL;
    ROLLBACK;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'R7 devices', N'detail of a calibrated device shows the customer''s location and language', N'1 row',
       IIF(@Err IS NULL, CONCAT(@N, N' rows'), LEFT(CONCAT(@Err, N' ', @Msg), 80)),
       CASE WHEN @OwnDevice IS NULL THEN N'SKIP - fixture missing'
            WHEN @Err IS NULL AND @N = 1 THEN N'PASS' ELSE N'FAIL' END;


/* =============================================================================================
   R8 - MBA-1063: GetCustomerDashboardData's query must survive passing 4000 characters.
   The query is built with CONCAT and +, and a chain of non-MAX strings is cut at 4000 characters
   without an error; the statement then ends mid-word and every search failed with error 137
   (Must declare the scalar variable "@Row..."). With a search the query was about 3925 characters
   with LF line endings and 4009 with CRLF, so whether R6 caught it depended on how the procedure
   happened to be deployed. The search text is a parameter, so a long search does not lengthen it.

   So this case takes the deployed body, puts a 500-character comment inside the query text, creates
   that as a scratch procedure and calls it with an empty search, which keeps the search clause in
   the query and matches every row. It must return the same rows as the procedure itself. The
   scratch procedure lives only inside the case's transaction.
   ============================================================================================= */
DECLARE @DashDef NVARCHAR(MAX) = OBJECT_DEFINITION(OBJECT_ID(N'dbo.GetCustomerDashboardData'));
DECLARE @DashName NVARCHAR(100) = N'[dbo].[GetCustomerDashboardData]',
        @DashMark NVARCHAR(100) = N';WITH ds',
        @DashSkip NVARCHAR(80) = NULL;
SET @DashSkip =
    CASE WHEN @Me IS NULL THEN N'SKIP - fixture missing'
         WHEN @DashDef IS NULL THEN N'SKIP - procedure not deployed'
         WHEN (LEN(@DashDef) - LEN(REPLACE(@DashDef, @DashName, N''))) / LEN(@DashName) <> 1
           OR (LEN(@DashDef) - LEN(REPLACE(@DashDef, @DashMark, N''))) / LEN(@DashMark) <> 1
              THEN N'SKIP - body changed shape, update R8' END;
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
IF @DashSkip IS NULL
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #Dash;
        INSERT #Dash EXEC dbo.GetCustomerDashboardData @LoggedInUserEmail = @Me, @RowsOfPage = 100000,
            @GlobalSearch = N'';
        SELECT @M = COUNT(*) FROM #Dash;

        SET @DashDef = REPLACE(REPLACE(@DashDef, @DashName, N'[dbo].[zzMBA1063_DashboardPadded]'),
                               @DashMark, @DashMark + N' /* ' + REPLICATE(N'x', 500) + N' */');
        EXEC (@DashDef);
        TRUNCATE TABLE #Dash;
        INSERT #Dash EXEC dbo.zzMBA1063_DashboardPadded @LoggedInUserEmail = @Me, @RowsOfPage = 100000,
            @GlobalSearch = N'';
        SELECT @N = COUNT(*) FROM #Dash;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
END;
INSERT @Out SELECT N'R8 long query', N'query over 4000 characters with a search: same rows as the procedure', CONCAT(@M, N' rows, no error'),
       IIF(@Err IS NULL, CONCAT(@N, N' rows'), LEFT(CONCAT(N'error ', @Err, N': ', @Msg), 80)),
       COALESCE(@DashSkip, CASE WHEN @Err IS NULL AND @N = @M THEN N'PASS' ELSE N'FAIL' END);


/* =============================================================================================
   R9 - MBA-1086: the device list reads dbo.fnCustomerDevices, the view for one customer.
   Joined to dbo.GetPortalCustomerIds, the view grouped every customer's visits before filtering:
   26-28 s on STAGE (2026-12-09) and the portal's "Failed to load devices". The function copies the
   view's rules, so the two must agree row for row - for every customer, not just the fixtures -
   and the list must stay fast. 5 s is far above today's 0.3 s and far below the failure.
   ============================================================================================= */
SELECT @N = NULL, @M = NULL, @Err = NULL, @Msg = NULL;
BEGIN TRY
    SELECT @N = COUNT(*) FROM (
        SELECT * FROM dbo.vwCustomerDevices
        EXCEPT
        SELECT f.* FROM (SELECT DISTINCT CustomerId FROM dbo.CustomerDevices) AS c
        CROSS APPLY dbo.fnCustomerDevices(c.CustomerId) AS f) AS x;
    SELECT @M = COUNT(*) FROM (
        SELECT f.* FROM (SELECT DISTINCT CustomerId FROM dbo.CustomerDevices) AS c
        CROSS APPLY dbo.fnCustomerDevices(c.CustomerId) AS f
        EXCEPT
        SELECT * FROM dbo.vwCustomerDevices) AS x;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
END CATCH;
INSERT @Out SELECT N'R9 devices', N'fnCustomerDevices = vwCustomerDevices for every customer', N'0 + 0 differing rows',
       IIF(@Err IS NULL, CONCAT(@N, N' + ', @M, N' differing rows'), LEFT(CONCAT(N'error ', @Err, N': ', @Msg), 80)),
       CASE WHEN @Err IS NULL AND @N = 0 AND @M = 0 THEN N'PASS' ELSE N'FAIL' END;

/* EXCEPT drops duplicates before it compares, so the counts are compared too, and neither side may
   return a device twice for one customer (review of PR #116). */
DECLARE @ViewRows INT, @FnRows INT, @ViewDup INT, @FnDup INT;
SELECT @Err = NULL, @Msg = NULL;
BEGIN TRY
    SELECT @ViewRows = COUNT(*) FROM dbo.vwCustomerDevices;
    SELECT @FnRows = COUNT(*) FROM (SELECT DISTINCT CustomerId FROM dbo.CustomerDevices) AS c
                                   CROSS APPLY dbo.fnCustomerDevices(c.CustomerId) AS f;
    SELECT @ViewDup = COUNT(*) FROM (SELECT CustomerId, CustomerDeviceID FROM dbo.vwCustomerDevices
                                     GROUP BY CustomerId, CustomerDeviceID HAVING COUNT(*) > 1) AS d;
    SELECT @FnDup = COUNT(*) FROM (SELECT f.CustomerId, f.CustomerDeviceID
                                   FROM (SELECT DISTINCT CustomerId FROM dbo.CustomerDevices) AS c
                                   CROSS APPLY dbo.fnCustomerDevices(c.CustomerId) AS f
                                   GROUP BY f.CustomerId, f.CustomerDeviceID HAVING COUNT(*) > 1) AS d;
END TRY
BEGIN CATCH
    SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
END CATCH;
INSERT @Out SELECT N'R9 devices', N'same row counts, no device twice for a customer on either side', N'equal counts, 0 + 0 doubled',
       IIF(@Err IS NULL, CONCAT(@ViewRows, N' / ', @FnRows, N' rows, ', @ViewDup, N' + ', @FnDup, N' doubled'),
           LEFT(CONCAT(N'error ', @Err, N': ', @Msg), 80)),
       CASE WHEN @Err IS NULL AND @ViewRows = @FnRows AND @ViewDup = 0 AND @FnDup = 0 THEN N'PASS' ELSE N'FAIL' END;

/* The busiest customer that a portal address actually reaches: among the 20 customers with the most
   shown devices, the first with an active contact whose set holds that customer. The single busiest
   one may have no such contact (on STAGE 2026-12-09 it had none), so it is not taken blindly. */
DECLARE @Busiest NVARCHAR(100) =
    (SELECT TOP (1) cc.CustomerContactEmail
     FROM (SELECT TOP (20) v.CustomerId, COUNT(*) AS Shown FROM dbo.vwCustomerDevices AS v
           GROUP BY v.CustomerId ORDER BY COUNT(*) DESC, v.CustomerId) AS top20
     JOIN dbo.CustomerContacts AS cc ON cc.CustomerId = top20.CustomerId
     WHERE ISNULL(cc.IsDeleted, 0) = 0 AND ISNULL(cc.IsActive, 1) = 1
       AND EXISTS (SELECT 1 FROM dbo.GetPortalCustomerIds(cc.CustomerContactEmail) AS p
                   WHERE p.CustomerId = top20.CustomerId)
     ORDER BY top20.Shown DESC, top20.CustomerId, cc.CustomerContactId);
DECLARE @Timed TABLE (Who NVARCHAR(20), Email NVARCHAR(100));
INSERT @Timed VALUES (N'@Me', @Me), (N'busiest customer', @Busiest);
DECLARE @TimedWho NVARCHAR(20), @TimedEmail NVARCHAR(100), @T0 DATETIME2, @Ms INT;
DECLARE timed CURSOR LOCAL FAST_FORWARD FOR SELECT Who, Email FROM @Timed;
OPEN timed;
FETCH NEXT FROM timed INTO @TimedWho, @TimedEmail;
WHILE @@FETCH_STATUS = 0
BEGIN
    SELECT @N = NULL, @Ms = NULL, @Err = NULL, @Msg = NULL;
    IF @TimedEmail IS NOT NULL
    BEGIN
        BEGIN TRY
            TRUNCATE TABLE #Dev;
            SET @T0 = SYSDATETIME();
            INSERT #Dev EXEC dbo.GetCustomerDeviceList @LoggedInUserEmail = @TimedEmail;
            SET @Ms = DATEDIFF(MILLISECOND, @T0, SYSDATETIME());
            SELECT @N = COUNT(*) FROM #Dev;
        END TRY
        BEGIN CATCH
            SELECT @Err = ERROR_NUMBER(), @Msg = ERROR_MESSAGE();
        END CATCH;
    END;
    INSERT @Out SELECT N'R9 devices', CONCAT(N'GetCustomerDeviceList within 5 s - ', @TimedWho), N'< 5000 ms',
           CASE WHEN @TimedEmail IS NULL THEN N'no contact'
                WHEN @Err IS NOT NULL THEN LEFT(CONCAT(N'error ', @Err, N': ', @Msg), 80)
                ELSE CONCAT(@Ms, N' ms, ', @N, N' rows') END,
           CASE WHEN @TimedEmail IS NULL THEN N'SKIP - fixture missing'
                WHEN @Err IS NULL AND @Ms < 5000 THEN N'PASS' ELSE N'FAIL' END;
    FETCH NEXT FROM timed INTO @TimedWho, @TimedEmail;
END;
CLOSE timed;
DEALLOCATE timed;

SELECT Seq, Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
