/*
    Tests for the customer-portal write procedures                                     MBA-903
        dbo.CreateCustomerPortalRequest, dbo.ResolveCustomerPortalRequest, dbo.DuplicateCustomerDevice
        Section 4 (MBA-996): requests that name devices through @CustomerDeviceIds.
    ---------------------------------------------------------------------------------------------
    Run against a database where the three procedures and dbo.GetPortalCustomerIds are deployed.
    Anything other than 'PASS' in Result is a failure; 'SKIP' means the database holds no row that
    fits the case, and says which.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as it
    found it. Each case needs its own: the procedures run with XACT_ABORT ON, so a THROW inside one
    rolls back the whole transaction it is in. Results are kept in a table variable, which a
    rollback does not touch.

    Fixtures are picked from the data, never hard-coded - identities differ between STAGE and PROD.
    No address is printed; the output names cases, not people.

        @Multi   an active address whose customer set holds live items under at least two customers
        @ItemA   a live item of the first of those customers, @ItemB of the second
        @Foreign a live item of a customer outside @Multi's set
        @Other   another active address whose set does not include @ItemA's customer, and not an
                 MBA user (staff may resolve any request)
        @Staff   an MBA user (dbo.Users) who is not a customer contact
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(100),
                    Expected NVARCHAR(80), Actual NVARCHAR(80), Result NVARCHAR(80));

DROP TABLE IF EXISTS #R;
CREATE TABLE #R (customerPortalRequestId BIGINT, customerId INT, customerName NVARCHAR(200),
                 itemCount INT, rejectedItemCount INT);
DROP TABLE IF EXISTS #Res;
CREATE TABLE #Res (customerPortalRequestId BIGINT, status NVARCHAR(20));
DROP TABLE IF EXISTS #Dup;
CREATE TABLE #Dup (customerDeviceId INT, serialNumber NVARCHAR(100));

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Multi NVARCHAR(100), @CustA INT, @CustB INT, @ItemA INT, @ItemB INT, @Foreign INT,
        @Other NVARCHAR(100), @Staff NVARCHAR(100), @PrimaryCust INT,
        @OwnSite INT, @ForeignSite INT;

;WITH live AS
(
    SELECT wp.CustomerId, MIN(it.OrderDetailsItemId) AS ItemId
    FROM dbo.OrderWorkPlans AS wp
    INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId AND ISNULL(od.IsDeleted, 0) = 0
    INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId   AND ISNULL(it.IsDeleted, 0) = 0
    GROUP BY wp.CustomerId
)
SELECT TOP (1) @Multi = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
FROM dbo.CustomerContacts AS cc
INNER JOIN live ON live.CustomerId = cc.CustomerId
LEFT JOIN (SELECT DISTINCT CustomerId FROM dbo.CustomerSites WHERE ISNULL(IsDeleted, 0) = 0) AS sited
    ON sited.CustomerId = cc.CustomerId
WHERE cc.IsDeleted = 0 AND ISNULL(cc.IsActive, 1) = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
GROUP BY LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
HAVING COUNT(DISTINCT cc.CustomerId) >= 2
ORDER BY MAX(CASE WHEN sited.CustomerId IS NOT NULL THEN 1 ELSE 0 END) DESC,   /* one of them owns a site */
         COUNT(DISTINCT cc.CustomerId), LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)));

/* the two customers of @Multi's set that hold live items, and one item of each */
DECLARE @Pair TABLE (Rn INT IDENTITY, CustomerId INT, ItemId INT);
INSERT @Pair (CustomerId, ItemId)
SELECT TOP (2) mine.CustomerId, x.ItemId
FROM dbo.GetPortalCustomerIds(@Multi) AS mine
CROSS APPLY (SELECT MIN(it.OrderDetailsItemId) AS ItemId
             FROM dbo.OrderWorkPlans AS wp
             INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId AND ISNULL(od.IsDeleted, 0) = 0
             INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId   AND ISNULL(it.IsDeleted, 0) = 0
             WHERE wp.CustomerId = mine.CustomerId) AS x
WHERE x.ItemId IS NOT NULL
ORDER BY CASE WHEN EXISTS (SELECT 1 FROM dbo.CustomerSites AS cs
                           WHERE cs.CustomerId = mine.CustomerId AND ISNULL(cs.IsDeleted, 0) = 0) THEN 0 ELSE 1 END,
         mine.CustomerId;

SELECT @CustA = CustomerId, @ItemA = ItemId FROM @Pair WHERE Rn = 1;
SELECT @CustB = CustomerId, @ItemB = ItemId FROM @Pair WHERE Rn = 2;
SELECT @PrimaryCust = CustomerId FROM dbo.GetPortalCustomerIds(@Multi) WHERE IsPrimary = 1;

SELECT TOP (1) @Foreign = it.OrderDetailsItemId
FROM dbo.OrderWorkPlans AS wp
INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId   AND ISNULL(it.IsDeleted, 0) = 0
WHERE wp.CustomerId NOT IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi))
ORDER BY it.OrderDetailsItemId;

SELECT TOP (1) @Other = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
FROM dbo.CustomerContacts AS cc
WHERE cc.IsDeleted = 0 AND ISNULL(cc.IsActive, 1) = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
  AND cc.CustomerId <> @CustA
  AND LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) <> @Multi
  AND NOT EXISTS (SELECT 1 FROM dbo.CustomerContacts AS c2
                  WHERE c2.CustomerId = @CustA AND c2.IsDeleted = 0
                    AND LOWER(LTRIM(RTRIM(c2.CustomerContactEmail))) = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))))
  /* MBA-1063: not staff either. ResolveCustomerPortalRequest lets any dbo.Users address resolve any
     request, so a contact who is also a user never gets 52014 in 2c. On PROD the first match was. */
  AND NOT EXISTS (SELECT 1 FROM dbo.Users AS u
                  WHERE LOWER(LTRIM(RTRIM(u.Email))) = LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))))
  /* and not reaching @CustA through its portal set either: the procedures decide ownership with
     dbo.GetPortalCustomerIds, which can cover customers the address is not a direct contact of */
  AND NOT EXISTS (SELECT 1 FROM dbo.GetPortalCustomerIds(LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))) AS s
                  WHERE s.CustomerId = @CustA)
ORDER BY cc.CustomerContactId;

SELECT TOP (1) @Staff = LOWER(LTRIM(RTRIM(u.Email)))
FROM dbo.Users AS u
WHERE u.Email LIKE N'%_@_%'
  AND NOT EXISTS (SELECT 1 FROM dbo.CustomerContacts AS cc
                  WHERE LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) = LOWER(LTRIM(RTRIM(u.Email))))
ORDER BY u.ID;

SELECT TOP (1) @OwnSite = cs.CustomerSiteId
FROM dbo.CustomerSites AS cs
WHERE cs.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi)) AND ISNULL(cs.IsDeleted, 0) = 0
ORDER BY cs.CustomerSiteId;

SELECT TOP (1) @ForeignSite = cs.CustomerSiteId
FROM dbo.CustomerSites AS cs
WHERE cs.CustomerId NOT IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi)) AND ISNULL(cs.IsDeleted, 0) = 0
ORDER BY cs.CustomerSiteId;

INSERT @Out SELECT N'0 fixtures', N'a multi-customer address with items under two customers',
       N'found', IIF(@ItemB IS NULL, N'missing', N'found'), IIF(@ItemB IS NULL, N'FAIL - nothing below can run', N'PASS');

DECLARE @Ids NVARCHAR(200), @Err INT, @Before INT, @After INT, @Req BIGINT, @N INT, @M INT;


/* =============================================================================================
   Section 1 - CreateCustomerPortalRequest
   ============================================================================================= */

/* 1a  items of two customers -> two requests, each with its own item */
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CONCAT(@ItemA, N',', @ItemB);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Quote', @ItemIds = @Ids, @DeviceCount = 2, @CalibrationLocation = N'lab';

    INSERT @Out SELECT N'1 create', N'1a split: one result row per owning customer', N'2 rows A,B',
           CONCAT((SELECT COUNT(*) FROM #R), N' rows'),
           IIF((SELECT COUNT(*) FROM #R) = 2
               AND EXISTS (SELECT 1 FROM #R WHERE customerId = @CustA AND itemCount = 1)
               AND EXISTS (SELECT 1 FROM #R WHERE customerId = @CustB AND itemCount = 1), N'PASS', N'FAIL');

    SELECT @N = COUNT(*)
    FROM #R AS r
    INNER JOIN dbo.CustomerPortalRequest     AS q ON q.CustomerPortalRequestId = r.customerPortalRequestId
    INNER JOIN dbo.CustomerPortalRequestItem AS i ON i.CustomerPortalRequestId = q.CustomerPortalRequestId
    INNER JOIN dbo.OrderDetailsItems  AS it ON it.OrderDetailsItemId = i.OrderDetailsItemId
    INNER JOIN dbo.OrderDetails       AS od ON od.OrderDetailId      = it.OrderDetailId
    INNER JOIN dbo.OrderWorkPlans     AS wp ON wp.OrderWorkPlanId    = od.OrderWorkPlanId
    WHERE q.CustomerId = wp.CustomerId AND q.CustomerId = r.customerId;
    INSERT @Out SELECT N'1 create', N'1a each stored item sits under the request of its own customer',
           N'2', CAST(@N AS NVARCHAR(10)), IIF(@N = 2, N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM #R AS r
    INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = r.customerPortalRequestId
    WHERE q.DeviceCount = 1 AND q.CustomerContactId IS NOT NULL AND q.Status = N'New';
    INSERT @Out SELECT N'1 create', N'1a split requests: DeviceCount = own items, contact set, New',
           N'2', CAST(@N AS NVARCHAR(10)), IIF(@N = 2, N'PASS', N'FAIL');

    SELECT @N = COUNT(*) FROM #R WHERE rejectedItemCount = 0;
    INSERT @Out SELECT N'1 create', N'1a rejectedItemCount 0 on every row', N'2',
           CAST(@N AS NVARCHAR(10)), IIF(@N = 2, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 create', N'1a split', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1b  one owned item + one foreign -> one request, the foreign one reported */
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CONCAT(@ItemA, N',', @Foreign);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'CalibrationExtension', @ItemIds = @Ids, @RequestedDate = '2027-01-01',
        @Reason = N'MBA-903 test';
    INSERT @Out SELECT N'1 create', N'1b partial: 1 request, itemCount 1, rejectedItemCount 1',
           N'1/1/1', CONCAT((SELECT COUNT(*) FROM #R), N'/', MAX(itemCount), N'/', MAX(rejectedItemCount)),
           IIF(COUNT(*) = 1 AND MAX(itemCount) = 1 AND MAX(rejectedItemCount) = 1 AND MAX(customerId) = @CustA,
               N'PASS', N'FAIL')
    FROM #R;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 create', N'1b partial', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1c  only foreign ids -> 52004, raised before anything is written (the empty-request bug: the
       old procedure filed a request with zero items here). If the procedure wrongly succeeds, the
       rows it wrote are counted inside the transaction and then rolled back like every case. */
SET @Err = NULL; SET @N = NULL;
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CAST(@Foreign AS NVARCHAR(12));
    SELECT @Before = COUNT(*) FROM dbo.CustomerPortalRequest;
    INSERT @Out SELECT N'1 create', N'1c (probe) foreign item id resolved', N'found',
           IIF(@Foreign IS NULL, N'missing', N'found'), IIF(@Foreign IS NULL, N'FAIL', N'PASS');
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'CalibrationCancellation', @ItemIds = @Ids, @Reason = N'MBA-903 test';
    SELECT @N = COUNT(*) - @Before FROM dbo.CustomerPortalRequest;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 create', N'1c all ids foreign -> THROW 52004, no request written', N'52004',
       COALESCE(CAST(@Err AS NVARCHAR(10)), CONCAT(N'no error, ', @N, N' request(s) written')),
       IIF(@Err = 52004, N'PASS', N'FAIL');

/* 1d  no ids at all is still legitimate -> one request under the primary customer */
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'ReportUpdate', @Reason = N'MBA-903 test';
    INSERT @Out SELECT N'1 create', N'1d no ids: 1 request, primary customer, 0 items',
           N'1/primary/0', CONCAT(COUNT(*), N'/', IIF(MAX(customerId) = @PrimaryCust, N'primary', N'other'), N'/', MAX(itemCount)),
           IIF(COUNT(*) = 1 AND MAX(customerId) = @PrimaryCust AND MAX(itemCount) = 0, N'PASS', N'FAIL')
    FROM #R;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 create', N'1d no ids', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1e  single-customer request keeps @DeviceCount as passed; junk ids are dropped, not counted */
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CONCAT(N' , abc, 99999999999, ', @ItemA);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Quote', @ItemIds = @Ids, @DeviceCount = 7, @CalibrationLocation = N'customer';
    SELECT @N = q.DeviceCount FROM #R INNER JOIN dbo.CustomerPortalRequest AS q
        ON q.CustomerPortalRequestId = #R.customerPortalRequestId;
    INSERT @Out SELECT N'1 create', N'1e one customer: DeviceCount 7 kept, junk ids dropped (0 rejected)',
           N'7/1/0', CONCAT(@N, N'/', MAX(itemCount), N'/', MAX(rejectedItemCount)),
           IIF(@N = 7 AND MAX(itemCount) = 1 AND MAX(rejectedItemCount) = 0, N'PASS', N'FAIL')
    FROM #R;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1 create', N'1e device count / junk ids', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1f  unknown address -> 52003 */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = N'nobody.mba903@example.invalid',
        @RequestType = N'ReportUpdate', @Reason = N'MBA-903 test';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1 create', N'1f unknown address -> THROW 52003', N'52003',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52003, N'PASS', N'FAIL');

/* 1g  a site outside the caller's set -> 52005; one inside it is accepted */
IF @ForeignSite IS NULL
    INSERT @Out SELECT N'1 create', N'1g foreign site -> THROW 52005', N'52005', N'-', N'SKIP - no foreign site';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CAST(@ItemA AS NVARCHAR(12));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL',
            @RequestedDate = '2027-01-01', @CustomerSiteId = @ForeignSite;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'1 create', N'1g foreign site -> THROW 52005', N'52005',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52005, N'PASS', N'FAIL');
END;

IF @OwnSite IS NULL
    INSERT @Out SELECT N'1 create', N'1g own site accepted', N'1 row', N'-', N'SKIP - caller has no site';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CAST(@ItemA AS NVARCHAR(12));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL',
            @RequestedDate = '2027-01-01', @CustomerSiteId = @OwnSite;
        INSERT @Out SELECT N'1 create', N'1g own site accepted', N'1 row',
               CONCAT((SELECT COUNT(*) FROM #R), N' row'), IIF((SELECT COUNT(*) FROM #R) = 1, N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1 create', N'1g own site accepted', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;


/* =============================================================================================
   Section 1b - review of PR #19: a split must not carry one customer's objects onto another's
   request, and every reference must be the caller's
   ============================================================================================= */
DECLARE @SiteA INT, @SiteALabelPart NVARCHAR(200), @NonPrimarySite INT, @NonPrimarySiteCust INT, @SiteCaller NVARCHAR(100),
        @ReportNo NVARCHAR(100), @ReportItem INT, @ReportCust INT, @ForeignReportNo NVARCHAR(100),
        @OrderB INT, @ForeignOrder INT;

SELECT TOP (1) @SiteA = cs.CustomerSiteId,
       @SiteALabelPart = COALESCE(NULLIF(LTRIM(RTRIM(cs.CustomerSiteDescription)), N''),
                                  NULLIF(LTRIM(RTRIM(cs.CustomerSiteAddress)), N''))
FROM dbo.CustomerSites AS cs
WHERE cs.CustomerId = @CustA AND ISNULL(cs.IsDeleted, 0) = 0
  AND COALESCE(NULLIF(LTRIM(RTRIM(cs.CustomerSiteDescription)), N''),
               NULLIF(LTRIM(RTRIM(cs.CustomerSiteAddress)), N'')) IS NOT NULL
ORDER BY cs.CustomerSiteId;

/* 1i needs its own caller: an address with a site under a NON-primary customer of its set */
;WITH live AS
(
    SELECT DISTINCT wp.CustomerId
    FROM dbo.OrderWorkPlans AS wp
    INNER JOIN dbo.OrderDetails      AS od ON od.OrderWorkPlanId = wp.OrderWorkPlanId
    INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailId   = od.OrderDetailId
),
multi AS
(
    SELECT LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) AS Email
    FROM dbo.CustomerContacts AS cc
    INNER JOIN live ON live.CustomerId = cc.CustomerId
    WHERE cc.IsDeleted = 0 AND ISNULL(cc.IsActive, 1) = 1 AND cc.CustomerContactEmail LIKE N'%_@_%'
    GROUP BY LOWER(LTRIM(RTRIM(cc.CustomerContactEmail)))
    HAVING COUNT(DISTINCT cc.CustomerId) >= 2
)
SELECT TOP (1) @SiteCaller = multi.Email, @NonPrimarySite = cs.CustomerSiteId, @NonPrimarySiteCust = cs.CustomerId
FROM multi
CROSS APPLY dbo.GetPortalCustomerIds(multi.Email) AS mine
INNER JOIN dbo.CustomerSites AS cs ON cs.CustomerId = mine.CustomerId AND ISNULL(cs.IsDeleted, 0) = 0
WHERE mine.IsPrimary = 0
ORDER BY multi.Email, cs.CustomerSiteId;

/* a report number carried by exactly one live item, of a customer in the set */
SELECT TOP (1) @ReportNo = LTRIM(RTRIM(it.MbaReportNumber)), @ReportItem = MIN(it.OrderDetailsItemId), @ReportCust = MIN(wp.CustomerId)
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId   = it.OrderDetailId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE ISNULL(it.IsDeleted, 0) = 0 AND NULLIF(LTRIM(RTRIM(it.MbaReportNumber)), N'') IS NOT NULL
  AND wp.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi))
GROUP BY LTRIM(RTRIM(it.MbaReportNumber))
HAVING COUNT(*) = 1
ORDER BY LTRIM(RTRIM(it.MbaReportNumber));

SELECT TOP (1) @ForeignReportNo = LTRIM(RTRIM(it.MbaReportNumber))
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId   = it.OrderDetailId
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE NULLIF(LTRIM(RTRIM(it.MbaReportNumber)), N'') IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.OrderDetailsItems AS i2
                  INNER JOIN dbo.OrderDetails   AS o2 ON o2.OrderDetailId   = i2.OrderDetailId
                  INNER JOIN dbo.OrderWorkPlans AS w2 ON w2.OrderWorkPlanId = o2.OrderWorkPlanId
                  WHERE LTRIM(RTRIM(i2.MbaReportNumber)) = LTRIM(RTRIM(it.MbaReportNumber))
                    AND w2.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi)))
ORDER BY it.OrderDetailsItemId;

SELECT @OrderB = od.OrderWorkPlanId
FROM dbo.OrderDetailsItems AS it INNER JOIN dbo.OrderDetails AS od ON od.OrderDetailId = it.OrderDetailId
WHERE it.OrderDetailsItemId = @ItemB;

SELECT @ForeignOrder = od.OrderWorkPlanId
FROM dbo.OrderDetailsItems AS it INNER JOIN dbo.OrderDetails AS od ON od.OrderDetailId = it.OrderDetailId
WHERE it.OrderDetailsItemId = @Foreign;

/* 1h  split + A's site: the site only on A's request; B's request has no site id and names it */
IF @SiteA IS NULL
    INSERT @Out SELECT N'1b review', N'1h split with a site', N'-', N'-', N'SKIP - customer A has no named site';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CONCAT(@ItemA, N',', @ItemB);
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01',
            @CustomerSiteId = @SiteA, @DeviceLocation = N'gate 3';
        SELECT @N = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
        WHERE q.CustomerId = @CustA AND q.CustomerSiteId = @SiteA AND q.DeviceLocation = N'gate 3';
        SELECT @M = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
        WHERE q.CustomerId = @CustB AND q.CustomerSiteId IS NULL
          AND LEFT(q.DeviceLocation, LEN(@SiteALabelPart)) = @SiteALabelPart AND q.DeviceLocation LIKE N'% | gate 3';
        INSERT @Out SELECT N'1b review', N'1h A keeps its site; B gets no site id, location starts with it', N'1/1',
               CONCAT(@N, N'/', @M), IIF(@N = 1 AND @M = 1, N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1b review', N'1h split with a site', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;

/* 1i  no items, a non-primary customer's site -> filed under the site's customer */
IF @NonPrimarySite IS NULL
    INSERT @Out SELECT N'1b review', N'1i no items + site', N'-', N'-', N'SKIP - no site of a non-primary customer';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @SiteCaller,
            @RequestType = N'Quote', @CalibrationLocation = N'customer', @CustomerSiteId = @NonPrimarySite;
        INSERT @Out SELECT N'1b review', N'1i no items + site -> the site''s customer, not the primary',
               N'site customer', IIF(MAX(customerId) = @NonPrimarySiteCust, N'site customer', N'other'),
               IIF(COUNT(*) = 1 AND MAX(customerId) = @NonPrimarySiteCust, N'PASS', N'FAIL')
        FROM #R;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1b review', N'1i no items + site', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;

/* 1j  own report number -> its item, under the item's customer */
IF @ReportNo IS NULL
    INSERT @Out SELECT N'1b review', N'1j own report number', N'-', N'-', N'SKIP - no single-item report in the set';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'ReportUpdate', @MbaReportNumber = @ReportNo, @Reason = N'MBA-903 test';
        INSERT @Out SELECT N'1b review', N'1j own report number -> 1 item, the item''s customer',
               N'1/1/owner', CONCAT(COUNT(*), N'/', MAX(itemCount), N'/', IIF(MAX(customerId) = @ReportCust, N'owner', N'other')),
               IIF(COUNT(*) = 1 AND MAX(itemCount) = 1 AND MAX(customerId) = @ReportCust, N'PASS', N'FAIL')
        FROM #R;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1b review', N'1j own report number', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;

/* 1k  another customer's report number -> 52007 */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'ReportUpdate', @MbaReportNumber = @ForeignReportNo, @Reason = N'MBA-903 test';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1b review', N'1k foreign report number -> THROW 52007', N'52007',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52007, N'PASS', N'FAIL');

/* 1l  another customer's order -> 52008 */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Shipment', @OrderWorkPlanId = @ForeignOrder, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1b review', N'1l foreign order -> THROW 52008', N'52008',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52008, N'PASS', N'FAIL');

/* 1m  own order of B, no items -> filed under B, not the primary */
BEGIN TRY
    BEGIN TRAN;
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Shipment', @OrderWorkPlanId = @OrderB, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01';
    INSERT @Out SELECT N'1b review', N'1m own order, no items -> the order''s customer',
           N'B', IIF(MAX(customerId) = @CustB, N'B', N'other'),
           IIF(COUNT(*) = 1 AND MAX(customerId) = @CustB, N'PASS', N'FAIL')
    FROM #R;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1b review', N'1m own order', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1n  B's order together with A's item -> 52010, not copied onto A's request */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CAST(@ItemA AS NVARCHAR(12));
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Shipment', @ItemIds = @Ids, @OrderWorkPlanId = @OrderB, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1b review', N'1n B''s order + A''s item -> THROW 52010', N'52010',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52010, N'PASS', N'FAIL');

/* 1o  another customer's device -> 52009 (CustomerDevices is empty, so the case makes its own) */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber)
    SELECT wp.CustomerId, N'MBA903-FOREIGN-SRC'
    FROM dbo.OrderDetailsItems AS it
    INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId   = it.OrderDetailId
    INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    WHERE it.OrderDetailsItemId = @Foreign;
    SET @N = CAST(SCOPE_IDENTITY() AS INT);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'DeviceRemoval', @CustomerDeviceId = @N, @Reason = N'MBA-903 test';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'1b review', N'1o foreign device -> THROW 52009', N'52009',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52009, N'PASS', N'FAIL');


/* 1p  a long location cannot push the site's name out of the 200 characters */
IF @SiteA IS NULL
    INSERT @Out SELECT N'1b review', N'1p long location', N'-', N'-', N'SKIP - customer A has no named site';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CONCAT(@ItemA, N',', @ItemB);
        TRUNCATE TABLE #R;
        DECLARE @LongLocation NVARCHAR(200) = REPLICATE(N'x', 200);
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01',
            @CustomerSiteId = @SiteA, @DeviceLocation = @LongLocation;
        SELECT @N = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
        WHERE q.CustomerId = @CustB AND LEFT(q.DeviceLocation, LEN(@SiteALabelPart)) = @SiteALabelPart AND LEN(q.DeviceLocation) = 200;
        INSERT @Out SELECT N'1b review', N'1p 200-char location: B''s still starts with the site name', N'1',
               CAST(@N AS NVARCHAR(10)), IIF(@N = 1, N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1b review', N'1p long location', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;

/* 1q  a blank description falls back to the address; a site with neither leaves no '' behind.
       The case makes its own sites for customer A, inside the transaction it rolls back. */
BEGIN TRY
    BEGIN TRAN;
    DECLARE @BlankSite INT, @BareSite INT;
    INSERT dbo.CustomerSites (CustomerId, CustomerSiteDescription, CustomerSiteAddress)
    VALUES (@CustA, N'   ', N'MBA903 test street 1');
    SET @BlankSite = CAST(SCOPE_IDENTITY() AS INT);
    INSERT dbo.CustomerSites (CustomerId, CustomerSiteDescription, CustomerSiteAddress)
    VALUES (@CustA, N'', NULL);
    SET @BareSite = CAST(SCOPE_IDENTITY() AS INT);

    SET @Ids = CONCAT(@ItemA, N',', @ItemB);
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01',
        @CustomerSiteId = @BlankSite;
    SELECT @N = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
    WHERE q.CustomerId = @CustB AND q.DeviceLocation = N'MBA903 test street 1';

    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'Shipment', @ItemIds = @Ids, @ShippingMethod = N'DHL', @RequestedDate = '2027-01-01',
        @CustomerSiteId = @BareSite;
    SELECT @M = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
    WHERE q.CustomerId = @CustB AND q.DeviceLocation IS NULL;

    INSERT @Out SELECT N'1b review', N'1q blank description -> address; no name at all -> NULL, not empty',
           N'1/1', CONCAT(@N, N'/', @M), IIF(@N = 1 AND @M = 1, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'1b review', N'1q blank description', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 1r  a report number together with another customer's item: the report number is written only
       on the request whose item carries it */
IF @ReportNo IS NULL
    INSERT @Out SELECT N'1b review', N'1r report number + other item', N'-', N'-', N'SKIP - no single-item report in the set';
ELSE
BEGIN
    BEGIN TRY
        BEGIN TRAN;
        DECLARE @OtherItem INT = IIF(@ReportCust = @CustB, @ItemA, @ItemB);
        SET @Ids = CAST(@OtherItem AS NVARCHAR(12));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'ReportUpdate', @ItemIds = @Ids, @MbaReportNumber = @ReportNo, @Reason = N'MBA-903 test';
        SELECT @N = COUNT(*) FROM #R INNER JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = #R.customerPortalRequestId
        WHERE (q.CustomerId = @ReportCust AND q.MbaReportNumber = @ReportNo)
           OR (q.CustomerId <> @ReportCust AND q.MbaReportNumber IS NULL);
        INSERT @Out SELECT N'1b review', N'1r report number only on the request whose item carries it',
               N'2 rows, 2 right', CONCAT((SELECT COUNT(*) FROM #R), N' rows, ', @N, N' right'),
               IIF((SELECT COUNT(*) FROM #R) = 2 AND @N = 2, N'PASS', N'FAIL');
        ROLLBACK;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out SELECT N'1b review', N'1r report number + other item', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
    END CATCH;
END;


/* =============================================================================================
   Section 2 - ResolveCustomerPortalRequest
   Each case files a fresh request for @CustA's item, then acts on it, inside one transaction.
   ============================================================================================= */

/* 2a  the filer cancels a New request -> Cancelled */
BEGIN TRY
    BEGIN TRAN;
    SET @Ids = CAST(@ItemA AS NVARCHAR(12));
    TRUNCATE TABLE #R;
    INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @RequestType = N'CalibrationExtension', @ItemIds = @Ids, @RequestedDate = '2027-01-01', @Reason = N'MBA-903 test';
    SELECT @Req = customerPortalRequestId FROM #R;
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Multi,
        @CustomerPortalRequestId = @Req, @Status = N'Cancelled';
    INSERT @Out SELECT N'2 resolve', N'2a customer cancels own New request', N'Cancelled',
           q.Status, IIF(q.Status = N'Cancelled' AND q.ResolvedDate IS NOT NULL, N'PASS', N'FAIL')
    FROM dbo.CustomerPortalRequest AS q WHERE q.CustomerPortalRequestId = @Req;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 resolve', N'2a customer cancels own New request', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 2b  once MBA has moved it to InProgress, the customer can no longer cancel -> 52016 */
IF @Staff IS NULL
    INSERT @Out SELECT N'2 resolve', N'2b cancel after InProgress -> THROW 52016', N'52016', N'-', N'SKIP - no staff user';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CAST(@ItemA AS NVARCHAR(12));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'CalibrationExtension', @ItemIds = @Ids, @RequestedDate = '2027-01-01', @Reason = N'MBA-903 test';
        SELECT @Req = customerPortalRequestId FROM #R;
        TRUNCATE TABLE #Res;
        INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Staff,
            @CustomerPortalRequestId = @Req, @Status = N'InProgress';
        TRUNCATE TABLE #Res;
        INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @CustomerPortalRequestId = @Req, @Status = N'Cancelled';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'2 resolve', N'2b cancel after InProgress -> THROW 52016', N'52016',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52016, N'PASS', N'FAIL');
END;

/* 2c  an address whose set does not hold the request's customer -> 52014 */
IF @Other IS NULL
    INSERT @Out SELECT N'2 resolve', N'2c stranger cancels -> THROW 52014', N'52014', N'-', N'SKIP - no other address';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        SET @Ids = CAST(@ItemA AS NVARCHAR(12));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi,
            @RequestType = N'CalibrationExtension', @ItemIds = @Ids, @RequestedDate = '2027-01-01', @Reason = N'MBA-903 test';
        SELECT @Req = customerPortalRequestId FROM #R;
        TRUNCATE TABLE #Res;
        INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Other,
            @CustomerPortalRequestId = @Req, @Status = N'Cancelled';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'2 resolve', N'2c stranger cancels -> THROW 52014', N'52014',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52014, N'PASS', N'FAIL');
END;


/* =============================================================================================
   Section 3 - DuplicateCustomerDevice
   dbo.CustomerDevices is empty on STAGE (2026-09-30), so each case inserts its own source device -
   only CustomerId is required - inside the transaction it rolls back. The caller's own device is
   put under a customer of the set that the old TOP (1) rule would NOT have picked, so 3a can only
   pass through the set.
   ============================================================================================= */
DECLARE @DevId INT, @ForeignDev INT, @ForeignCust INT, @SiteElsewhere INT, @Serial NVARCHAR(100),
        @Top1Cust INT, @DevCust INT;

SELECT TOP (1) @Top1Cust = cc.CustomerId
FROM dbo.CustomerContacts AS cc
WHERE cc.IsDeleted = 0 AND LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) = @Multi
ORDER BY cc.CustomerContactId;
SET @DevCust = IIF(@CustB <> @Top1Cust, @CustB, @CustA);

SELECT @ForeignCust = wp.CustomerId
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId   = it.OrderDetailId
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE it.OrderDetailsItemId = @Foreign;

SELECT TOP (1) @SiteElsewhere = cs.CustomerSiteId
FROM dbo.CustomerSites AS cs
WHERE cs.CustomerId <> @DevCust AND ISNULL(cs.IsDeleted, 0) = 0
ORDER BY cs.CustomerSiteId;

/* 3a  copy with a new serial -> one copy, under the source device's customer, no date inherited */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber, NextCalibrationDate)
    VALUES (@DevCust, N'MBA903-SRC', '2027-06-01');
    SET @DevId = CAST(SCOPE_IDENTITY() AS INT);
    SET @Serial = CONCAT(N'MBA903-', LEFT(REPLACE(CAST(NEWID() AS NVARCHAR(36)), N'-', N''), 12));
    TRUNCATE TABLE #Dup;
    INSERT #Dup EXEC dbo.DuplicateCustomerDevice @LoggedInUserEmail = @Multi,
        @CustomerDeviceId = @DevId, @SerialNumbers = @Serial;
    SELECT @N = COUNT(*) FROM #Dup INNER JOIN dbo.CustomerDevices AS d ON d.CustomerDeviceID = #Dup.customerDeviceId
    WHERE d.CustomerId = @DevCust AND d.NextCalibrationDate IS NULL AND d.SerialNumber = @Serial
      AND d.CustomerDeviceID <> @DevId;
    INSERT @Out SELECT N'3 duplicate', N'3a copy lands under the source device''s customer, no date', N'1',
           CAST(@N AS NVARCHAR(10)), IIF(@N = 1, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'3 duplicate', N'3a copy', N'no error', LEFT(ERROR_MESSAGE(), 80), N'FAIL';
END CATCH;

/* 3b  a device of a customer outside the caller's set -> 52022 */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerDevices (CustomerId, SerialNumber) VALUES (@ForeignCust, N'MBA903-FOREIGN-SRC');
    SET @ForeignDev = CAST(SCOPE_IDENTITY() AS INT);
    TRUNCATE TABLE #Dup;
    INSERT #Dup EXEC dbo.DuplicateCustomerDevice @LoggedInUserEmail = @Multi,
        @CustomerDeviceId = @ForeignDev, @SerialNumbers = N'MBA903-FOREIGN';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'3 duplicate', N'3b foreign device -> THROW 52022', N'52022',
       ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52022, N'PASS', N'FAIL');

/* 3c  a site of another customer -> 52025 */
IF @SiteElsewhere IS NULL
    INSERT @Out SELECT N'3 duplicate', N'3c other customer''s site -> THROW 52025', N'52025', N'-', N'SKIP - no such site';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CustomerDevices (CustomerId, SerialNumber) VALUES (@DevCust, N'MBA903-SRC');
        SET @DevId = CAST(SCOPE_IDENTITY() AS INT);
        TRUNCATE TABLE #Dup;
        INSERT #Dup EXEC dbo.DuplicateCustomerDevice @LoggedInUserEmail = @Multi,
            @CustomerDeviceId = @DevId, @SerialNumbers = N'MBA903-SITE', @CustomerSiteId = @SiteElsewhere;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 duplicate', N'3c other customer''s site -> THROW 52025', N'52025',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52025, N'PASS', N'FAIL');
END;


/* =============================================================================================
   4 - MBA-996 phase 4: requests that name devices (@CustomerDeviceIds)
     @DevReg     a device dbo.vwCustomerDevices shows for a customer of @Multi's set, with a visit
     @DevForeign a shown device of a customer outside the set
     typed devices are inserted inside each case's transaction ('MBA996T-' serials)
   ============================================================================================= */
DECLARE @DevReg INT, @DevRegCust INT, @DevRegLine INT, @DevForeign INT, @Typed4 INT, @N4 INT, @M4 INT, @V4 NVARCHAR(80);

SELECT TOP (1) @DevReg = v.CustomerDeviceID, @DevRegCust = v.CustomerId, @DevRegLine = v.LatestOrderDetailsItemId
FROM dbo.vwCustomerDevices AS v
WHERE v.CustomerId IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi)) AND v.LatestOrderDetailsItemId IS NOT NULL
ORDER BY v.CustomerDeviceID;

SELECT TOP (1) @DevForeign = v.CustomerDeviceID
FROM dbo.vwCustomerDevices AS v
WHERE v.CustomerId NOT IN (SELECT CustomerId FROM dbo.GetPortalCustomerIds(@Multi))
ORDER BY v.CustomerDeviceID;

IF @DevReg IS NULL OR @DevForeign IS NULL
    INSERT @Out SELECT N'4 devices', N'fixtures: a shown device of the set with a visit, a foreign one', N'found',
           N'missing', N'SKIP - section 4 cannot run';
ELSE
BEGIN
    /* 4a a quote for a device typed in by the customer: one item with the device and no order line */
    SELECT @Err = NULL, @N4 = NULL, @V4 = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CustomerDevices (CustomerId, SerialNumber) VALUES (@DevRegCust, N'MBA996T-quote');
        SET @Typed4 = CAST(SCOPE_IDENTITY() AS INT);
        SET @V4 = CAST(@Typed4 AS NVARCHAR(20));
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @CustomerDeviceIds = @V4;
        SELECT @N4 = COUNT(*) FROM #R AS r
        JOIN dbo.CustomerPortalRequest AS q ON q.CustomerPortalRequestId = r.customerPortalRequestId
        JOIN dbo.CustomerPortalRequestItem AS i ON i.CustomerPortalRequestId = r.customerPortalRequestId
        WHERE r.itemCount = 1 AND r.rejectedItemCount = 0 AND r.customerId = @DevRegCust
          AND q.CustomerDeviceId = @Typed4 AND i.CustomerDeviceId = @Typed4
          AND i.OrderDetailsItemId IS NULL AND i.SerialNumber = N'MBA996T-quote';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4a quote for a typed device: 1 item, the device, no order line', N'1',
           IIF(@Err IS NULL, CAST(@N4 AS NVARCHAR(10)), CONCAT(N'error ', @Err)), IIF(@Err IS NULL AND @N4 = 1, N'PASS', N'FAIL');

    /* 4b a quote for a registered device: the item's order line is its latest visit */
    SELECT @Err = NULL, @N4 = NULL, @V4 = CAST(@DevReg AS NVARCHAR(20));
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @CustomerDeviceIds = @V4;
        SELECT @N4 = COUNT(*) FROM #R AS r
        JOIN dbo.CustomerPortalRequestItem AS i ON i.CustomerPortalRequestId = r.customerPortalRequestId
        WHERE r.itemCount = 1 AND i.CustomerDeviceId = @DevReg AND i.OrderDetailsItemId = @DevRegLine;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4b quote for a registered device: item line = its latest visit', N'1',
           IIF(@Err IS NULL, CAST(@N4 AS NVARCHAR(10)), CONCAT(N'error ', @Err)), IIF(@Err IS NULL AND @N4 = 1, N'PASS', N'FAIL');

    /* 4c the same device sent both ways is one item */
    SELECT @Err = NULL, @N4 = NULL, @M4 = NULL;
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        DECLARE @Line4 NVARCHAR(20) = CAST(@DevRegLine AS NVARCHAR(20));
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @ItemIds = @Line4, @CustomerDeviceIds = @V4;
        SELECT @N4 = SUM(itemCount), @M4 = MAX(rejectedItemCount) FROM #R;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4c a device sent as order line and as device: 1 item, 0 rejected', N'1 / 0',
           IIF(@Err IS NULL, CONCAT(@N4, N' / ', @M4), CONCAT(N'error ', @Err)),
           IIF(@Err IS NULL AND @N4 = 1 AND @M4 = 0, N'PASS', N'FAIL');

    /* 4d an order line alone also records its device */
    SELECT @Err = NULL, @N4 = NULL;
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'CalibrationExtension',
            @ItemIds = @Line4, @Reason = N'MBA996T';
        SELECT @N4 = COUNT(*) FROM #R AS r
        JOIN dbo.CustomerPortalRequestItem AS i ON i.CustomerPortalRequestId = r.customerPortalRequestId
        WHERE i.OrderDetailsItemId = @DevRegLine AND i.CustomerDeviceId = @DevReg;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4d an order line alone: the item records its device', N'1',
           IIF(@Err IS NULL, CAST(@N4 AS NVARCHAR(10)), CONCAT(N'error ', @Err)), IIF(@Err IS NULL AND @N4 = 1, N'PASS', N'FAIL');

    /* 4e device ids on a request about a visit -> 52011 */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'CalibrationExtension',
            @CustomerDeviceIds = @V4, @Reason = N'MBA996T';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4e device ids on an extension -> THROW 52011', N'52011',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52011, N'PASS', N'FAIL');

    /* 4f only another customer's device -> 52004 */
    SELECT @Err = NULL, @V4 = CAST(@DevForeign AS NVARCHAR(20));
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @CustomerDeviceIds = @V4;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4f only a foreign device -> THROW 52004', N'52004',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52004, N'PASS', N'FAIL');

    /* 4g own device + foreign device: the foreign one is dropped and counted */
    SELECT @Err = NULL, @N4 = NULL, @M4 = NULL, @V4 = CONCAT(@DevReg, N',', @DevForeign);
    BEGIN TRY
        BEGIN TRAN;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @CustomerDeviceIds = @V4;
        SELECT @N4 = SUM(itemCount), @M4 = MAX(rejectedItemCount) FROM #R;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4g own + foreign device: 1 item, 1 rejected', N'1 / 1',
           IIF(@Err IS NULL, CONCAT(@N4, N' / ', @M4), CONCAT(N'error ', @Err)),
           IIF(@Err IS NULL AND @N4 = 1 AND @M4 = 1, N'PASS', N'FAIL');

    /* 4h a device the customer hid is not theirs to quote -> 52004 */
    SELECT @Err = NULL, @V4 = CAST(@DevReg AS NVARCHAR(20));
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.CustomerDevices SET IsDeleted = 1 WHERE CustomerDeviceID = @DevReg;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'Quote',
            @CustomerDeviceIds = @V4;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4h a hidden device -> THROW 52004', N'52004',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52004, N'PASS', N'FAIL');

    /* 4i the single @CustomerDeviceId follows the same rule: a hidden device -> 52009 */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.CustomerDevices SET IsDeleted = 1 WHERE CustomerDeviceID = @DevReg;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'DeviceRemoval',
            @CustomerDeviceId = @DevReg, @Reason = N'MBA996T';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4i a hidden device as @CustomerDeviceId -> THROW 52009', N'52009',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err = 52009, N'PASS', N'FAIL');
    /* 4j an order line whose device the customer hid: the item records no device */
    SELECT @Err = NULL, @N4 = NULL;
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.CustomerDevices SET IsDeleted = 1 WHERE CustomerDeviceID = @DevReg;
        TRUNCATE TABLE #R;
        INSERT #R EXEC dbo.CreateCustomerPortalRequest @LoggedInUserEmail = @Multi, @RequestType = N'CalibrationExtension',
            @ItemIds = @Line4, @Reason = N'MBA996T';
        SELECT @N4 = COUNT(*) FROM #R AS r
        JOIN dbo.CustomerPortalRequestItem AS i ON i.CustomerPortalRequestId = r.customerPortalRequestId
        WHERE i.OrderDetailsItemId = @DevRegLine AND i.CustomerDeviceId IS NULL;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 devices', N'4j an order line of a hidden device: item has no device id', N'1',
           IIF(@Err IS NULL, CAST(@N4 AS NVARCHAR(10)), CONCAT(N'error ', @Err)), IIF(@Err IS NULL AND @N4 = 1, N'PASS', N'FAIL');END;

INSERT @Out SELECT N'4 devices', N'no test row left behind', N'0',
       CAST((SELECT COUNT(*) FROM dbo.CustomerDevices WHERE SerialNumber LIKE N'MBA996T-%')
          + (SELECT COUNT(*) FROM dbo.CustomerPortalRequest WHERE Reason = N'MBA996T') AS NVARCHAR(10)),
       IIF(EXISTS (SELECT 1 FROM dbo.CustomerDevices WHERE SerialNumber LIKE N'MBA996T-%')
           OR EXISTS (SELECT 1 FROM dbo.CustomerPortalRequest WHERE Reason = N'MBA996T'), N'FAIL', N'PASS');

SELECT Seq, Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
