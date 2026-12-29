-- Mirrors the definition deployed on STAGE (Calibrator) as of 2026-10-26 (MBA-1002),
-- plus the three MBA-802 humidity columns, already on STAGE but not yet in this file on develop,
-- plus SpecificationReferenceEn (MBA-623), which goes to STAGE with that ticket.
-- MBA-980: ControllerType is no longer returned and the column is dropped; the controller is
-- stored per chamber cycle in CalibrationCycles (see dbo.AssignProductIdentificationData's header).
-- MBA-1004: returns ShouldShowPercentOfSpec (STAGE 2026-11-16; checked identical to STAGE before it).
-- MBA-800: returns SecondaryMeasurementUnitId, SecondaryMeasurementUnit (ShortNameEn, e.g. %RH) and
-- SecondaryMeasurementValueList (checked identical to STAGE before it, 2026-11-19).
-- MBA-984: returns BillingCycles (checked identical to STAGE before it, 2026-12-03).
-- MBA-1038: returns ThermocoupleType.
-- MBA-920: an empty slot returns its own line's OrderDetailId / OrderLineCnt / OrdersProductTypeId, and
-- the OrderDetails joins are pinned to the work plan (a line id on two plans multiplied rows).
-- PR #130 review: deleted devices no longer take slots, the two unused CalibratorsToWorkPlan joins are
-- removed (two live assignments doubled every row), and a NULL OrderLineCnt no longer stops at one slot.
-- Review 2/3: rn is partitioned by line, and every slot takes its line columns (categories, address,
-- ActualCalibrationDate) from its own line, not from r. A deleted device never comes back, even when
-- asked for by @OrderDetailsItems (decided 2026-12-14: returning it let a calibrator save onto a retired row).
-- Regenerated from the live object; see the in-body comments for what each change does
-- and why. Do not hand-edit without redeploying — this file is a mirror, not the source.
-- =============================================
-- Author:		Kate Zashalovska
-- Create date: 18/06/2026
-- Description:	
-- JiraLink: 
-- =============================================

CREATE OR ALTER PROCEDURE [dbo].[GetOrderDetailsDevices]
@OrderWorkPlanId INT,
@OrderDetailId INT = NULL,
@LoggedInUserEmail NVARCHAR(50) = NULL,
@OrderDetailsItems INT =NULL
AS

DECLARE @LoggedInUserId INT = 0
DECLARE @SourceId TINYINT
DECLARE @IsUserCalibrator BIT 

SELECT 
	@LoggedInUserId  = d.UserId 
   ,@SourceId = d.SourceId
   ,@IsUserCalibrator = IIF(ur.UserRoleName = N'Calibrator',1,0)
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d
JOIN dbo.Users as u ON d.UserId  = u.ID
JOIN dbo.UserRoles as ur ON u.UserRoleId = ur.UserRoleId

-- MBA-1002: the calibrator's MABA prefix on this work plan, and the highest number already used with it
-- on any live device. A generated MABA No continues after that number: numbering by slot position gave
-- 39 empty slots on PROD (2026-10-26) a number another device already carried.
DECLARE @MbaPrefix NVARCHAR(200), @MbaPrefixMaxNo INT = 0
IF @IsUserCalibrator = 1
BEGIN
	SELECT TOP 1 @MbaPrefix = NULLIF(LTRIM(RTRIM(ctwp.OrderDetailsMbaReportNumber)), '')
	FROM [dbo].[CalibratorsToWorkPlan] as ctwp
	WHERE ctwp.[OrderWorkPlanId] = @OrderWorkPlanId AND ctwp.[CalibratorId] = @LoggedInUserId AND ctwp.IsDeleted = 0
	ORDER BY ctwp.[OrderDetailsMbaReportNumber] DESC

	IF @MbaPrefix IS NOT NULL
		SELECT @MbaPrefixMaxNo = ISNULL(MAX(TRY_CAST(SUBSTRING(i.MbaReportNumber, LEN(@MbaPrefix) + 2, 20) AS INT)), 0)
		FROM [dbo].[OrderDetailsItems] as i
		WHERE ISNULL(i.IsDeleted, 0) = 0
		  AND LEFT(i.MbaReportNumber, LEN(@MbaPrefix) + 1) = @MbaPrefix + N'/'
END

DECLARE @Today DATE = dbo.fnIsraelToday();  /* MBA-1020: the lab's today, read once */

;WITH numbers
as
(
-- MBA: a line gets as many slots as it has devices, never fewer than OrderLineCnt. The
-- recursion used to stop at OrderLineCnt, so a line carrying more items than its count
-- (32476 on LA26103958: count 1, items 11058 and 11059) silently dropped the surplus item,
-- and the wizard opened it to 'no items'.
SELECT 1 as cnt, od.OrderLineCnt, od.OrderDetailId, od.OrdersProductTypeId, od.OrderWorkPlanId,
       Slots = CASE WHEN ic.ItemCount > ISNULL(od.OrderLineCnt, 0) THEN ic.ItemCount ELSE ISNULL(od.OrderLineCnt, 0) END
FROM [dbo].[OrderDetails] as od 
OUTER APPLY (SELECT ItemCount = COUNT(*) FROM [dbo].[OrderDetailsItems] AS i
             WHERE i.OrderDetailId = od.OrderDetailId AND ISNULL(i.IsDeleted, 0) = 0) AS ic
WHERE od.OrderWorkPlanId = @OrderWorkPlanId
UNION ALL
SELECT n.cnt +1, od.OrderLineCnt, od.OrderDetailId, od.OrdersProductTypeId, od.OrderWorkPlanId, n.Slots
FROM numbers as n
-- MBA-920: joined on the line only. The OrderLineCnt equality was never true for a NULL count, so such a
-- line stopped at one slot however many live devices it had; Slots already carries the bound.
JOIN [dbo].[OrderDetails] as od ON od.OrderDetailId = n.OrderDetailId
WHERE od.OrderWorkPlanId = @OrderWorkPlanId
AND n.cnt < n.Slots
)
,
result as
(
SELECT 
wp.[OrderWorkPlanId],
wp.[OrderNumber],
wp.[CustomerId],
cust.[CustomerName],
cust.[CustomerNameENG],
cust.[CustomerAddress] as [CustAddress],
cust.[CustomerCity] as [CustCity],
cust.[CustomerAddressENG] as [CustAddressENG],
cust.[CustomerCityENG] as [CustCityENG],
od.[OrderDetailId],
od.[OrderLineCnt],
od.[OrdersProductTypeId],
opt.[OrdersProductTypeName] as [OrdersProductType],
odi.[OrderDetailsItemId],
@Today AS [ActualCalibrationDate],  /* MBA-1020: a calendar date - the lab's today */	
odi.[NextCalibrationDate],	
odi.[SerialNumber],
odi.[ManufacturerNumber],
odi.[DeviceModel],
odi.[AdditionalDeviceNumber],	
odi.[MbaReportNumber],
od.[MainCategoryId],	
omc.[MainCategoryName] as [OrdersMainCategory],
od.SecondaryCategoryId as [OrdersSecondaryCategoryId],
oc.[SecondaryCategoryName] as [OrdersSecondaryCategory],
odi.[CalibrationSpecificationId],
mc.Name as [CalibrationSpecification],
odi.[SpecificationReferenceId],	
sr.[Name] as [SpecificationReference],
sr.[NameEn] as [SpecificationReferenceEn], -- MBA-623: the name on an English report
odi.[MeasurementUnitId],
mu.ShortNameHe as [MeasurementUnit],
odi.[MeasurementPoints],	
odi.[MeasurementValueList],	
odi.[ProductLocation],
--e.[EquipmentNames], will be deprecated
scs.[StatusDescriptionENG] as [CalibrationStatus],
scs.[StatusDescriptionHEB] as [CalibrationStatusHEB],
odi.Accuracy,
odi.IsManuallyAdded,
odi.IsChecked,
odi.StickerAmount,
odi.StickerTypeId,
stit.StatusDescriptionHEB as StickerType,
cust.SignatureAmount as CustomerSignatureAmount, -- MBA-1005
-- MBA-1002: ordered by item, not by the partition column, so a device keeps its slot (and the MABA No
-- generated from that slot's position) between loads.
-- MBA-920 (PR #130 review 2): partitioned by the line, not by odi.OrderDetailId, which is NULL for every
-- line with no item: they all shared one partition, so only one of them got rn = 1 and the others' first
-- slot lost its line columns (categories, ActualCalibrationDate).
ROW_NUMBER() OVER( PARTITION BY od.OrderDetailId ORDER BY odi.OrderDetailsItemId) as rn
 FROM [dbo].[OrderWorkPlans] as wp 
JOIN  [dbo].[OrderDetails] as od ON od.OrderWorkPlanId = wp.OrderWorkPlanId
LEFT JOIN [dbo].[Customers] as cust ON wp.CustomerId = cust.CustomerId
-- MBA-920: live devices only. Slots count only live items, but deleted ones were joined and numbered
-- here too, so a deleted device took a slot (STAGE: 401 lines showed one) and pushed a live device past
-- the last slot (3 dropped). The procedure does not return IsDeleted, so no screen could tell them apart.
-- That includes a device asked for by @OrderDetailsItems: one deleted while the wizard had it open (by a
-- user, or retired by ReconcileCancelledServiceCalls) returns nothing rather than a dead row that the
-- calibrator could save onto and that no list would show again (PR #130 review 3, decided 2026-12-14).
LEFT JOIN [dbo].[OrderDetailsItems] as odi ON od.OrderDetailId = odi.OrderDetailId AND ISNULL(odi.IsDeleted, 0) = 0
LEFT JOIN [dbo].[OrdersProductTypes] as opt ON od.[OrdersProductTypeId] = opt.[OrdersProductTypeId]
LEFT JOIN [dbo].[MainCategories] as omc ON od.[MainCategoryId] = omc.ID
LEFT JOIN [dbo].[SecondaryCategories] as oc ON od.[SecondaryCategoryId] = oc.ID
LEFT JOIN [dbo].[MeasurementsSpecifications] mc ON odi.[CalibrationSpecificationId] = mc.ID
LEFT JOIN [dbo].[SpecificationReference] as sr ON odi.[SpecificationReferenceId] = sr.ID
LEFT JOIN [dbo].[MeasurementDeviceUnits] as mu ON odi.[MeasurementUnitId] = mu.MeasurementDeviceUnitId
LEFT JOIN [dbo].[Statuses] as scs ON odi.[CalibrationStatusId] = scs.StatusId
LEFT JOIN [dbo].[Statuses] as stit ON odi.StickerTypeId = stit.StatusId
-- MBA-920: the CalibratorsToWorkPlan join that stood here is gone. It fed no column, and a calibrator with
-- two live assignments on the plan (4 pairs on STAGE) got every row twice, which also shifted rn.
WHERE wp.[OrderWorkPlanId] = @OrderWorkPlanId
)
,
-- MBA-1002: each unnumbered slot's place among all the work plan's unnumbered slots, counted here rather
-- than in the final SELECT, whose WHERE narrows to one device when @OrderDetailsItems is passed (the app
-- does), which would make every device "first".
mbaGen as
(
SELECT n.OrderDetailId, n.cnt,
       ROW_NUMBER() OVER (ORDER BY IIF(NULLIF(LTRIM(RTRIM(r.[MbaReportNumber])), '') IS NULL, 0, 1), n.OrderDetailId, n.cnt) as GenNo
FROM numbers as n
LEFT JOIN result as r ON r.OrderDetailId = n.OrderDetailId and r.rn = n.cnt
)
SELECT
FIRST_VALUE(r.[OrderWorkPlanId]) OVER(ORDER BY r.[OrderWorkPlanId] DESC) as [OrderWorkPlanId],
FIRST_VALUE(r.[OrderNumber]) OVER(ORDER BY r.[OrderWorkPlanId] DESC) as [OrderNumber],
FIRST_VALUE(r.[CustomerId]) OVER(ORDER BY r.[OrderWorkPlanId] DESC) as [CustomerId],
FIRST_VALUE(r.[CustomerName]) OVER(ORDER BY r.[OrderWorkPlanId] DESC) as [CustomerName],
FIRST_VALUE(r.[CustomerNameENG]) OVER(ORDER BY r.[OrderWorkPlanId] DESC) as [CustomerNameENG],
-- MBA-920: the line's own values, from its slot. These were FIRST_VALUE(...) OVER(PARTITION BY r.OrderDetailId),
-- and every slot with no item has r.OrderDetailId NULL, so all the work plan's empty slots fell into one
-- partition and took one arbitrary line's id, count and product type: STAGE LA26101808 returned its five
-- empty slots (lines 55, 55, 56, 57 and 58's second) all as line 58. 1,287 STAGE work plans have empty
-- slots on two or more lines. n is always this row's line (r is joined on it), so nothing else changes.
n.[OrderDetailId],
n.[OrderLineCnt],
n.[OrdersProductTypeId],
COALESCE(opt1.[OrdersProductTypeName],opt2.[OrdersProductTypeName]) AS [OrdersProductType],
COALESCE(opt1.[OrdersProductTypeNameENG],opt2.[OrdersProductTypeNameENG]) AS [OrdersProductTypeENG],
r.[OrderDetailsItemId],
-- MBA-920 (PR #130 review 3): this and the other line columns below come from the slot's own line (odp and
-- its lookups, the plan's customer), not from r: a slot after a line's devices has no r row, so it came
-- back with NULL categories and ActualCalibrationDate, and an address of ', '.
@Today AS [ActualCalibrationDate],  /* MBA-1020: a calendar date - the lab's today */
r.[NextCalibrationDate],	
r.[SerialNumber],
r.[ManufacturerNumber],
r.[DeviceModel],
r.[AdditionalDeviceNumber],	
-- MBA-1002: build the MABA No from the calibrator's prefix only when there is a prefix. With no
-- assignment on the work plan, or an empty OrderDetailsMbaReportNumber, CHARINDEX(NULL, ...) is NULL,
-- the IIF fell to CONCAT(NULL, '', n), and page 1 showed and then saved a bare row number ('1', '2')
-- over the device's real MABA No. On STAGE 2026-10-26, 17 of 21 live assignments had no prefix.
-- MBA-1002 (approved 2026-10-26): a device that already has a MABA No keeps it; before, a stored
-- number without the prefix was replaced by prefix + n, and page 1 saved that over Priority's number.
-- A generated number gets the '/' that 8,585 of 8,668 live devices use (the prefix is stored without
-- it, and the validator screens list only NNNNNNN/x), and is numbered by line and slot: the old
-- ROW_NUMBER was ordered by the column it was partitioned by, so the number could change between loads.
-- Approved 2026-10-28: the number is @MbaPrefixMaxNo + the slot's place among the unnumbered slots, so it
-- never repeats one in use, and saving the first slot leaves the next slot's number unchanged.
CASE
	WHEN @MbaPrefix IS NOT NULL
	 AND NULLIF(LTRIM(RTRIM(r.[MbaReportNumber])), '') IS NULL
	THEN CONCAT(@MbaPrefix, '/', @MbaPrefixMaxNo + g.GenNo)
ELSE r.[MbaReportNumber]
END as [MbaReportNumber],
odp.[MainCategoryId] as [OrdersMainCategoryId],
omcp.[MainCategoryName] as [OrdersMainCategory],
odp.[SecondaryCategoryId] as [OrdersSecondaryCategoryId],
ocp.[SecondaryCategoryName] as [OrdersSecondaryCategory],
r.[CalibrationSpecificationId],	
r.[CalibrationSpecification],
r.[SpecificationReferenceId],	
r.[SpecificationReference],
r.[SpecificationReferenceEn],
r.[MeasurementUnitId],
r.[MeasurementUnit],
r.[MeasurementPoints],	
r.[MeasurementValueList],	
r.[ProductLocation],
--r.[EquipmentNames],
r.[CalibrationStatus],
r.[CalibrationStatusHEB],
r.[Accuracy],
r.[IsManuallyAdded],
r.IsChecked,
r.StickerAmount,
r.StickerTypeId,
r.StickerType,
ds.EnvironmentalConditions,
odi.SecondCalibratorId,
odi.MainCalibratorId,
-- MBA-1005: the report's approver (second signature), and whether the customer requires that to be
-- a second person: Customers.SignatureAmount = 2 (agreed 06/12, Jira 38651; 0 and 1 do not).
odi.ReportApproverId,
-- MBA-1005: per customer, so taken like the customer columns above: a slot with no saved item has r = NULL
CAST(IIF(FIRST_VALUE(r.CustomerSignatureAmount) OVER(ORDER BY r.[OrderWorkPlanId] DESC) = 2, 1, 0) AS BIT) AS RequiresSecondPersonSignature,
odi.Volume,
odi.VisualCheck,
odi.ShouldShowGraphV,
-- MBA-1004: the Report screen's "% of Spec" choice, so the second calibrator sees the first one's.
-- Written by dbo.SetReportDisplayOptions; 0 = unchecked. ISNULL because odi is LEFT JOINed: an
-- empty slot with no item row still reads as unchecked, never NULL.
ISNULL(odi.ShouldShowPercentOfSpec, CAST(0 AS BIT)) AS ShouldShowPercentOfSpec,
-- MBA-984: the chamber line's billing cycle count, set by a department head through
-- dbo.SetReportDisplayOptions. NULL = same as the report's own cycle count (the app shows that).
odi.BillingCycles,
odi.ShouldShowCertificateIcon,
odi.ReportPageSettings,          -- MBA-1005: the Report screen's choices (JSON), for the approver
-- MBA-1074: the calibration's result as Priority's conclusion code (99/37/38/39/40/45), for calibration
-- history: the issued result only (the one the approver signed); see dbo.fnCalibrationConclusion. NULL = none.
cc.CalibrationConclusion,
odi.RequiredProbability,
odi.ReportLanguage,
CONCAT(u.FirstName,' ',u.LastName) as CalibratorFullName,
COALESCE(odi.SiteAddress,cs.CustomerSiteAddress, CONCAT(custp.[CustomerAddress], ', ', custp.[CustomerCity])) as SiteAddress,
COALESCE(cs.CustomerSiteAddressENG, IIF(custp.[CustomerAddressENG] IS NOT NULL AND custp.[CustomerCityENG] IS NOT NULL, CONCAT(custp.[CustomerAddressENG], ', ', custp.[CustomerCityENG]), custp.[CustomerAddressENG])) as SiteAddressENG,
odi.ProductLocation,
odi.[OrdersDeviceManufacturer],
odi.[DiagramMapLink],
-- MBA-855: the Identification screen reads these three, and AssignProductIdentificationData
-- writes them, but they were never returned, so the screen opened with them empty (STAGE item
-- 2371 stores Reference Documents '14' and showed none). Saving the screen then wrote the empty
-- list back.
odi.[SpecificationReferenceIds],
odi.[Tolerance],
odi.[Resolution],
-- MBA-802: the humidity set of a humidity device (its unit is always %RH). NULL on every other device.
odi.[HumidityAccuracy],
odi.[HumidityTolerance],
odi.[HumidityResolution],
-- MBA-800: the chamber's second measured value (Temperature + RH). NULL = temperature only.
-- Its Guard Band, tolerance and resolution are the three Humidity* columns above.
odi.[SecondaryMeasurementUnitId],
smu.[ShortNameEn] as [SecondaryMeasurementUnit],
odi.[SecondaryMeasurementValueList],
-- MBA-1038: the customer's thermocouple type (T, S, R, K, J, E). NULL = not read in mV.
odi.[ThermocoupleType],
-- MBA-666: Calibration Item / device description sourced from Priority (amaba.dbo.PART +
-- FAMILY) and the CRM free-text blocks, all served from the local cache refreshed by
-- dbo.RefreshCrmTextCache - no per-request linked-server round-trip.
cpi.[PartDescription]   as [PartDescription],    -- PART.PARTDES  (numbers appear in visual order)
cpi.[FamilyId]          as [DeviceFamilyId],     -- PART.FAMILY
cpi.[FamilyDescription] as [DeviceFamily],       -- FAMILY.FAMILYDES, e.g. מאזניים / מד לחץ / תנור
cct.[CatalogText]       as [TextToCatalogNumber],-- טקסט למק"ט   (PARTTEXT)
cdt.[DeviceText]        as [TextToDevice]        -- טקסט למכשיר  (SERNUMBERSTEXT)
FROM  numbers as n
LEFT JOIN result as r ON  r.OrderDetailId = n.OrderDetailId and r.rn = n.cnt
LEFT JOIN mbaGen as g ON g.OrderDetailId = n.OrderDetailId AND g.cnt = n.cnt
LEFT JOIN [dbo].[OrdersProductTypes] as opt1 ON n.[OrdersProductTypeId] = opt1.[OrdersProductTypeId]
LEFT JOIN [dbo].[OrdersProductTypes] as opt2 ON r.[OrdersProductTypeId] = opt2.[OrdersProductTypeId]
-- MBA-920: a CalibratorsToWorkPlan join stood here too; it fed no column and doubled rows (see result).
LEFT JOIN [dbo].[OrderDetailsItems] as odi ON n.OrderDetailId = odi.OrderDetailId AND odi.[OrderDetailsItemId] = r.[OrderDetailsItemId]
LEFT JOIN [dbo].[Users] as u ON odi.MainCalibratorId = u.ID
LEFT JOIN [dbo].[MeasurementDeviceUnits] as smu ON smu.MeasurementDeviceUnitId = odi.[SecondaryMeasurementUnitId] -- MBA-800
-- MBA-920: OrderDetails is joined once, off the numbers CTE and pinned to the slot's work plan.
-- OrderDetailId is an identity but STAGE has one on two work plans (58: LA26101808 and LA26101817, test
-- data); joined on the id alone, this join and a second one through odi (removed in review 3, its only
-- use was the site) doubled that line's rows: LA26101808 returned its one device four times.
LEFT JOIN [dbo].[OrderDetails]   as odp ON odp.OrderDetailId = n.OrderDetailId AND odp.OrderWorkPlanId = n.OrderWorkPlanId
-- MBA-920 (PR #130 review 3): the line columns of every slot, from its own line and the plan's customer.
-- The site was reached through od (only slots with a device); odp is the same line for those.
LEFT JOIN [dbo].[CustomerSites] as cs ON odp.CustomerSiteId = cs.CustomerSiteId
LEFT JOIN [dbo].[MainCategories] as omcp ON odp.[MainCategoryId] = omcp.ID
LEFT JOIN [dbo].[SecondaryCategories] as ocp ON odp.[SecondaryCategoryId] = ocp.ID
LEFT JOIN [dbo].[OrderWorkPlans] as wpp ON wpp.OrderWorkPlanId = n.OrderWorkPlanId
LEFT JOIN [dbo].[Customers] as custp ON custp.CustomerId = wpp.CustomerId
-- resolve by CATALOG NUMBER: OrderDetails.PART is wrong on 169 lines (it points at a different
-- Priority product), while PartName is authoritative and PART.PARTNAME is unique.
LEFT JOIN [dbo].[CrmPartInfo]    as cpi ON cpi.PartName = odp.PartName
LEFT JOIN [dbo].[CrmCatalogText] as cct ON cct.PART     = cpi.PART
LEFT JOIN [dbo].[CrmDeviceText]  as cdt ON cdt.SERN = odi.SERN
OUTER APPLY dbo.fnCalibrationConclusion(odi.OrderDetailId, odi.OrderDetailsItemId, odi.Doc, odi.CalibrationConclusion, odi.RemarksLockedDate, odi.CalibrationStatusId) as cc -- MBA-1074
OUTER APPLY
(
SELECT 
	ShortNameEn as MeasurementDeviceUnitEn,
	ShortNameHe as MeasurementDeviceUnitHeb,
	ic.NominalValue,
	ic.Tolerance,
	ic.MinToleranceBorder,
	ic.MaxToleranceBorder
FROM [dbo].[CalibrationEnvironmentalConditions] as ic
JOIN [dbo].[MeasurementDeviceUnits] as mu ON ic.MeasurementDeviceUnitId = mu.MeasurementDeviceUnitId
WHERE ic.OrderDetailsItemId = r.[OrderDetailsItemId] and ic.IsDeleted = 0
FOR JSON PATH
) as ds(EnvironmentalConditions)
WHERE (@OrderDetailsItems IS NULL OR r.OrderDetailsItemId = @OrderDetailsItems)
ORDER BY [OrderDetailId]
option (maxrecursion 0)
    