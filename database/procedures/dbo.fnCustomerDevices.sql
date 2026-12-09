/*
    dbo.fnCustomerDevices                                                               MBA-1086
    ---------------------------------------------------------------------------------------------
    dbo.vwCustomerDevices for ONE customer: the same rows and columns as
        SELECT * FROM dbo.vwCustomerDevices WHERE CustomerId = @CustomerId
    For a procedure that reads a customer's devices through a join, which today means every caller of
    dbo.GetPortalCustomerIds:

        FROM dbo.GetPortalCustomerIds(@LoggedInUserEmail) AS mine
        CROSS APPLY dbo.fnCustomerDevices(mine.CustomerId) AS v

    WHY IT EXISTS
    -------------
    The view filters AFTER it has grouped the visits per device (VisitCount) and ranked them
    (latest visit). SQL Server pushes a filter below that grouping only when the value is known at
    compile time: a constant, a variable or a parameter. A customer id that arrives through a join -
    dbo.GetPortalCustomerIds joined to the view, as dbo.GetCustomerDeviceList did - is not, so the
    plan rebuilt the visit aggregates against all of CustomerDevices (591,800 rows on STAGE).
    STAGE 2026-12-09, contact of customer 545 (192 devices):
        view WHERE CustomerId = 545                 0.4 s
        GetPortalCustomerIds JOIN view             26-28 s   (the portal's request gave up: MBA-1086)
        same with a table variable / IN / APPLY    ~28 s
    Here the customer is a parameter of the function, written into the WHERE of the visit lines,
    so every caller filters before grouping, whatever the shape of its query.

    KEEP IT IN STEP WITH THE VIEW
    -----------------------------
    The display rules are the view's (see its header) and are copied here line for line; only the two
    "= @CustomerId" filters are new. database/tests/Test-CustomerPortalReads.sql (R9) checks that the
    function returns exactly the view's rows, and as many of them, for every customer. Change both, or
    that test fails.

    Callers: dbo.GetCustomerDeviceList, dbo.CreateCustomerPortalRequest (the selected devices).
    A lookup by one device id as a parameter is fast through the view itself (dbo.GetCustomerDeviceDetail,
    dbo.AssignCustomerDevicesData).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

CREATE OR ALTER FUNCTION dbo.fnCustomerDevices (@CustomerId INT)
RETURNS TABLE
AS
RETURN
WITH VisitLines AS
(
    SELECT d.CustomerDeviceID, d.CustomerId, i.OrderDetailsItemId, i.Doc, i.ActualCalibrationDate,
           i.NextCalibrationDate, wp.OrderWorkPlanId
    FROM dbo.OrderDetailsItems AS i
    JOIN dbo.OrderDetails      AS od ON od.OrderDetailId   = i.OrderDetailId
    JOIN dbo.OrderWorkPlans    AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    JOIN dbo.CustomerDevices   AS d  ON d.SERN = i.SERN AND d.CustomerId = wp.CustomerId
    WHERE wp.CustomerId = @CustomerId
      AND i.SERN IS NOT NULL
      AND ISNULL(i.IsDeleted, 0) = 0  AND ISNULL(i.IsCancelled, 0) = 0
      AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
      AND wp.IsCancelled = 0
),
VisitCounts AS
(
    SELECT CustomerDeviceID, CustomerId, COUNT(DISTINCT COALESCE(Doc, -OrderDetailsItemId)) AS VisitCount
    FROM VisitLines
    GROUP BY CustomerId, CustomerDeviceID
),
LatestVisit AS
(
    SELECT CustomerDeviceID, CustomerId, OrderDetailsItemId, Doc, ActualCalibrationDate, NextCalibrationDate,
           ROW_NUMBER() OVER (PARTITION BY CustomerId, CustomerDeviceID
                              ORDER BY OrderWorkPlanId DESC, OrderDetailsItemId DESC) AS rn
    FROM VisitLines
),
Shown AS
(
    SELECT vc.CustomerDeviceID, vc.CustomerId, vc.VisitCount
    FROM VisitCounts AS vc
    UNION ALL
    SELECT d.CustomerDeviceID, d.CustomerId, 0
    FROM dbo.CustomerDevices AS d
    WHERE d.CustomerId = @CustomerId
      AND (d.SERN IS NULL OR d.AddedInPortal = 1)
      AND NOT EXISTS (SELECT 1 FROM VisitCounts AS vc WHERE vc.CustomerDeviceID = d.CustomerDeviceID)
)
SELECT
    d.CustomerDeviceID,
    s.CustomerId,
    d.SERN,
    CAST(CASE WHEN d.SERN IS NOT NULL THEN 1 ELSE 0 END AS BIT)        AS IsRegistered,
    d.SerialNumber,
    d.SerialKey,
    d.Model,
    d.OrdersDeviceManufacturer,
    d.ManufacturerNumber,
    d.AdditionalDeviceNumber,
    d.DevicePart,
    d.DeviceTypeName,
    d.DeviceDescription,
    d.OrdersProductTypeId,
    d.MainCategoryId,
    d.SecondaryCategoryId,
    d.CustomerSiteId,
    d.CustomerContactId,
    d.DeviceLocation,
    d.Accuracy,
    d.CalibrationIntervalMonths,
    d.ReportLanguage,
    d.SpecificationReferenceId,
    d.MeasurementsSpecificationId,
    d.PrimaryMeasurmentUnitId,
    d.SecondaryMeasurmentUnitId,
    d.NeedsReview,
    d.CreatedDate,
    d.AddedInPortal,
    s.VisitCount,
    lv.OrderDetailsItemId                                              AS LatestOrderDetailsItemId,
    lv.Doc                                                             AS LatestDoc,
    lv.ActualCalibrationDate                                           AS LastCalibrationDate,
    CASE WHEN d.SERN IS NOT NULL THEN lv.NextCalibrationDate
         ELSE COALESCE(lv.NextCalibrationDate, d.NextCalibrationDate) END AS NextCalibrationDate
FROM Shown AS s
JOIN dbo.CustomerDevices AS d ON d.CustomerDeviceID = s.CustomerDeviceID
LEFT JOIN LatestVisit AS lv ON lv.CustomerId = s.CustomerId AND lv.CustomerDeviceID = s.CustomerDeviceID AND lv.rn = 1
WHERE d.IsDeleted = 0
  AND d.IsInactiveInSource = 0;
GO
