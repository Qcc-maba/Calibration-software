



-- =============================================

-- Author:		Eduard Kudlaiev

-- Create date: 24/11/2025

-- Description:	Get ungrouped devices data to show lowest level data about device for calibration

-- MBA-940: the SpecialTreatment column (the special-care status name) is gone, from the result,
-- @GlobalSearch and therefore from @OrderBy; no order detail ever had a special-care type.
-- Deploy only after the app's packing screen stops reading and sorting by it.

-- =============================================

CREATE OR ALTER PROCEDURE [dbo].[GetDevicesUngroupedByOrder]

	@OrderNumber NVARCHAR(20) = NULL,

	@MainCategories NVARCHAR(MAX) = NULL,

	@SecondaryCategories NVARCHAR(MAX) = NULL,

	@DeviceManufacturer NVARCHAR(50) = NULL,

	@DeviceModels NVARCHAR(MAX) = NULL,

	@GlobalSearch NVARCHAR(MAX) = NULL,

	@Page NVARCHAR(100) = 'coordinator-orders',

    @PageNumber AS INT = 1,                  -- Resulting page for pagination, starting in 1

    @RowsOfPage AS INT = 10,                 -- Result page size

    @OrderBy AS NVARCHAR(MAX) = 'OrderNumber',      -- OrderBy column

    @OrderByAsc AS BIT = 1,                   -- OrderBy direction (ASC/DESC)

	@OrderWorkPlanIds NVARCHAR(MAX) = NULL,

	@OrderWorkDetailsItemsIds NVARCHAR(MAX) = NULL,

	@ExcludeAwaitingCollectionOrders BIT = 0

AS

BEGIN



SET NOCOUNT ON;



--IF @OrderNumber IS NULL OR @OrderWorkPlanIds IS NULL 

--	THROW 51000, 'Parameters @OrderNumber or @OrderWorkPlanIds should be specified.',1

/*

Filter logic by page

/coordinator-orders - @page = ‘coordinator-orders’ 

/external-schedule - @page = ‘external-schedule’

/internal-orders - @page = ‘internal-orders’

/calibration-wizard - @page = ‘calibration-wizard’ 

/external-orders - @page = 'external-orders'

*/

/*-------------------------------------------------*/



DECLARE @ExtIntFilter BIT = NULL



IF @Page IN (N'external-schedule',N'external-orders',N'coordinator-orders') SET @ExtIntFilter = 0 -- IsInHouse = 0 for external orders



IF @Page IN (N'internal-orders') SET @ExtIntFilter = 1 -- IsInHouse = 0 for internal orders



IF @ExcludeAwaitingCollectionOrders = 1

BEGIN

   

	DROP TABLE IF EXISTS #AwaitingCollectionOrders

	CREATE TABLE #AwaitingCollectionOrders(OrderWorkPlanId INT)



	INSERT #AwaitingCollectionOrders(OrderWorkPlanId)

	SELECT wp.OrderWorkPlanId

	FROM [dbo].[OrderWorkPlans] as wp

	JOIN Statuses as s ON wp.OrderOverallStatusId = s.StatusId

	WHERE s.StatusDescriptionENG='AwaitingCollection'

/*	SELECT od.OrderWorkPlanId

	FROM [dbo].[OrderDetails] as od

	JOIN [dbo].[OrderDetailsItems] as itm ON itm.OrderDetailId = od.OrderDetailId

	LEFT JOIN [dbo].[Statuses] as scs ON itm.CalibrationStatusId = scs.StatusId

	GROUP BY od.OrderWorkPlanId

	HAVING MIN(COALESCE(scs.StatusDescriptionENG,'N/A')) = MAX(COALESCE(scs.StatusDescriptionENG,'N/A'))

	AND MAX(COALESCE(scs.StatusDescriptionENG,'N/A')) IN('AwaitingCollection','ReadyForPacking','AwaitingCollection','ReadyForDelivery')

	*/

	CREATE UNIQUE CLUSTERED INDEX IDX_AwaitingCollectionOrders ON #AwaitingCollectionOrders(OrderWorkPlanId)







END



/*-------------------------------------------------*/	



/*IF @OrderBy NOT IN 

(N'OrderNumber',

N'OrderId',N'OrderDetailId',N'OrderDetailsItemId',

N'DeviceType',N'DepartmentId',N'MainCategory',N'SecondCategory',N'SerialNumber',N'AdditionalDeviceNumber',N'DeviceModel',N'MbaReportNumber',N'DeviceManufacturer',

N'CalibrationStatus',N'IsChecked',N'CustomerId',N'ActualCalibrationDate',N'CalibrationDeadline',N'CustomerName',N'Calibrators'

)

THROW 51000, 'Incorrect value for parameter @OrderBy. Available values 

|OrderNumber

|OrderId|OrderDetailId|OrderDetailsItemId

|DeviceType|DepartmentId|MainCategory|SecondCategory|SerialNumber|AdditionalDeviceNumber|DeviceModel|MbaReportNumber|DeviceManufacturer

|CalibrationStatus|IsChecked|CustomerId|ActualCalibrationDate|CalibrationDeadline|CustomerName|Calibrators

', 1;*/



DROP TABLE IF EXISTS #MainCategories

CREATE TABLE #MainCategories

(

MainCategory NVARCHAR(50) 

)

INSERT #MainCategories(MainCategory)

SELECT DISTINCT CAST(v.Value AS NVARCHAR(50)) FROM dbo.ParseCSVToTable(@MainCategories) as v





DROP TABLE IF EXISTS #SecondaryCategories

CREATE TABLE #SecondaryCategories

(

SecondaryCategory NVARCHAR(50) 

)

INSERT #SecondaryCategories(SecondaryCategory)

SELECT DISTINCT v.Value FROM dbo.ParseCSVToTable(@SecondaryCategories) as v



DROP TABLE IF EXISTS #DeviceModels

CREATE TABLE #DeviceModels

(

DeviceModel NVARCHAR(30) 

)

INSERT #DeviceModels(DeviceModel)

SELECT DISTINCT v.Value FROM dbo.ParseCSVToTable(@DeviceModels) as v





DECLARE @StatusesForOrders NVARCHAR(MAX)



SELECT @StatusesForOrders=STRING_AGG(s.StatusId,',')

FROM [dbo].[Statuses] as s

JOIN [dbo].[StatusesCategories] as sc ON s.StatusCategoryId = sc.StatusCategoryId

/*  MBA-926: this excluded 'Executed', which is not a status in dbo.Statuses (STAGE 2026-12-10:
    the twelve OrderStatus rows are 65-76 and none is named that), so it excluded nothing and a
    closed order would have stayed on the packing screen. The status meant is 75 Finished,
    the one the packer, driver and external calibrator set when an order is closed.
    Same fix as MBA-902 made in dbo.GetWorkPlanData for the coordinator and validator screens. */
WHERE sc.StatusDescriptionENG='OrderStatus' AND s.StatusDescriptionENG <> 'Finished'





/*  MBA-944: on the packing screen the status comes from the DELIVERY NOTE.

    OrderWorkPlans.OrderOverallStatusId is essentially never advanced - 1,239 orders sit on
    'WaitingForCalibration' and exactly one on anything else - so every packing row reported
    'waiting for calibration'. That is not one of the five statuses the packing badge knows
    (Figma 5429-395), so the front end mapped it to undefined and the column rendered a dash on
    219 of 220 orders.

    The rule, from Eliran (01/09): an order that HAS A REPORT is awaiting confirmation, and moves
    on from there according to what the validation station decides.

    So the trigger is the report, not the delivery note. The first version of this fix read the
    delivery note - the packing screen lists only rows that have one, so on that screen the two
    almost coincide: of 2,580 packing rows, 2,574 carry both and 6 carry a note with no report.
    At order level that is 219 of 220 orders holding a report. Reading the report is what the rule
    actually says, and it does not drift from it on the 6.

    This is a derivation, not a stored value, because nothing maintains the stored one - so it
    stays correct for every report written after today without anyone re-running anything.

    Read from dbo.Statuses rather than written as a literal, so the wording lives in one place.  */
DECLARE @AwaitConfHeb NVARCHAR(200), @AwaitConfEng NVARCHAR(200);
SELECT @AwaitConfHeb = s2.StatusDescriptionHEB,
       @AwaitConfEng = s2.StatusDescriptionENG
FROM [dbo].[Statuses] as s2
JOIN [dbo].[StatusesCategories] as sc2 ON s2.StatusCategoryId = sc2.StatusCategoryId
WHERE sc2.StatusDescriptionENG = 'OrderStatus' AND s2.StatusDescriptionENG = 'AwaitingConfirmation';

/*  MBA-919: the packing screen shows ExpectedReturnDate (original) and ActualReturnDate (current)
    in place of the reception and calibration dates. Both are sparse - about a third of packing
    rows carry them - so a plain ORDER BY ... ASC opened the screen on blank rows, because SQL
    Server sorts NULLs first. Rows that HAVE a value come first in both directions and the
    requested direction orders them, the same treatment GetWorkPlanData gives these two columns
    on the validator (MBA-905). The expression is the column itself rather than the alias, since
    ORDER BY cannot use a select-list alias inside an expression.
    Many rows share a date and two thirds share NULL, so the table's primary key
    (OrderDetailId, OrderDetailsItemId - the item id alone is not unique) ends the sort: without it
    the order of ties is arbitrary and OFFSET/FETCH paging could repeat or skip rows. */
DECLARE @SortExpr NVARCHAR(200) = NULL;
IF @OrderBy = N'ExpectedReturnDate' SET @SortExpr = N'itm.ExpectedReturnDate';
IF @OrderBy = N'ActualReturnDate'   SET @SortExpr = N'itm.ActualReturnDate';
IF @SortExpr IS NOT NULL
BEGIN
    SET @OrderBy = CONCAT(N'IIF(', @SortExpr, N' IS NULL,1,0) ASC, ', @SortExpr,
                          CASE WHEN @OrderByAsc = 0 THEN N' DESC' ELSE N' ASC' END,
                          N', od.OrderDetailId ASC, itm.OrderDetailsItemId ASC');
    SET @OrderByAsc = NULL;
END

DECLARE @sql NVARCHAR(MAX) =

CONCAT(

'SELECT

     IIF(',COALESCE(@ExtIntFilter,0),' = 1,itm.MbaReportNumber,op.OrderNumber) as OrderNumber

	,od.OrderWorkPlanId as OrderId

	,od.OrderDetailId

	,itm.OrderDetailsItemId

	,opt.OrdersProductTypeName AS DeviceType

	,mc.ID AS DepartmentId

	,mc.MainCategoryName as MainCategory

	,sc.SecondaryCategoryName AS SecondCategory

	,itm.SerialNumber

    ,itm.AdditionalDeviceNumber

	,itm.DeviceModel

	,itm.MbaReportNumber

	,itm. OrdersDeviceManufacturer as DeviceManufacturer

	,cals.[StatusDescriptionHEB] as CalibrationStatus

	,'
/*  Scoped to the packing page, exactly like the delivery-note filter further down, so no other
    screen changes. An order that HAS reached a real packing status keeps it - only the orders
    still parked on WaitingForCalibration are read from the note. */
,CASE WHEN @Page = N'packing' THEN CONCAT(
    'CASE WHEN ordst.[StatusDescriptionENG] = ''WaitingForCalibration''
               AND EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems] r
                           JOIN [dbo].[OrderDetails] rd ON rd.OrderDetailId = r.OrderDetailId
                           WHERE rd.OrderWorkPlanId = op.OrderWorkPlanId
                             AND ISNULL(r.IsDeleted,0) = 0
                             AND NULLIF(LTRIM(RTRIM(r.MbaReportNumber)),'''') IS NOT NULL)
          THEN N''', @AwaitConfHeb, '''
          ELSE ordst.[StatusDescriptionHEB] END as OrderStatus
    ,CASE WHEN ordst.[StatusDescriptionENG] = ''WaitingForCalibration''
               AND EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems] r
                           JOIN [dbo].[OrderDetails] rd ON rd.OrderDetailId = r.OrderDetailId
                           WHERE rd.OrderWorkPlanId = op.OrderWorkPlanId
                             AND ISNULL(r.IsDeleted,0) = 0
                             AND NULLIF(LTRIM(RTRIM(r.MbaReportNumber)),'''') IS NOT NULL)
          THEN N''', @AwaitConfEng, '''
          ELSE ordst.[StatusDescriptionENG] END as OrderStatusENG')
     ELSE 'ordst.[StatusDescriptionHEB] as OrderStatus
    ,ordst.[StatusDescriptionENG] as OrderStatusENG' END, '

	,itm.[IsChecked]

	,op.[CustomerId]

	,itm.[ActualCalibrationDate]

	,itm.ExpectedReturnDate as CalibrationDeadline

	,itm.ExpectedReturnDate

	,itm.ActualReturnDate

	,c.CustomerName

	,cbl.Calibrators

	,itm.CustomerReceivingDate

	,itm.ShippingDoc	

	,itm.ShippingAddress

	,c.CustomerAddress

	,custeqv.details as AdditionalEquipment

	,op.ShipTypeDesc as ShippingMethod

	,itm.[StickerAmount]

	,stist.[StatusDescriptionHEB] as [StickerType]

	,COUNT(1) OVER() as ItemsCount

FROM [dbo].[OrderDetails] as od

JOIN [dbo].[OrderWorkPlans] as op ON od.OrderWorkPlanId = op.OrderWorkPlanId

LEFT JOIN [dbo].[OrderDetailsItems] as itm ON itm.OrderDetailId = od.OrderDetailId

LEFT JOIN [dbo].[Customers] as c ON op.[CustomerId] = c.[CustomerId]

LEFT JOIN [dbo].[MainCategories] as mc ON od.MainCategoryId = mc.ID

LEFT JOIN [dbo].[SecondaryCategories] sc ON od.SecondaryCategoryId = sc.ID

LEFT JOIN [dbo].[OrdersProductTypes] as opt ON od.OrdersProductTypeId = opt.OrdersProductTypeId

LEFT JOIN [dbo].[Statuses] as cals ON cals.[StatusId] = itm.[CalibrationStatusId]

LEFT JOIN [dbo].[Statuses] as ordst ON ordst.[StatusId] = op.[OrderOverallStatusId]

LEFT JOIN [dbo].[Statuses] as stist ON stist.[StatusId] = itm.[StickerTypeId]

OUTER APPLY

(

SELECT [OrderWorkPlanId]

      ,STRING_AGG(CONCAT(u.FirstName,'' '',u.LastName),'','') as Calibrators

  FROM [dbo].[CalibratorsToWorkPlan] as c

  JOIN [dbo].[Users] as u ON c.[CalibratorId] = u.[ID]

  WHERE op.OrderWorkPlanId = c.[OrderWorkPlanId] 

  GROUP BY [OrderWorkPlanId]

) as cbl 

OUTER APPLY

(

SELECT

    d.OrderDetailsItemId,

    ''['' +

    STRING_AGG(

        CONCAT(''{'',

       ''"ItemsCount":'', d.[ItemsCount],'','',

       ''"AccessoryDescription":'',''"'',d.[AccessoryDescription],''",'',

       ''"AccessoryLocation":'',''"'',d.[AccessoryLocation],''"'',

       ''}''

        ),

        '',''

    )

    + '']'' AS details

FROM [dbo].[ClientAccessoryOrderDetailsItems] AS d

WHERE d.OrderDetailsItemId = itm.OrderDetailsItemId

GROUP BY d.OrderDetailsItemId

) as custeqv

'

,IIF(@OrderWorkPlanIds IS NOT NULL,' JOIN STRING_SPLIT('''+@OrderWorkPlanIds+''','','') as wpf ON op.OrderWorkPlanId = wpf.value',' ')

,IIF(@OrderWorkDetailsItemsIds IS NOT NULL,' JOIN STRING_SPLIT('''+@OrderWorkDetailsItemsIds+''','','') as wpf1 ON itm.OrderDetailsItemId = wpf1.value',' ')

,IIF(@MainCategories IS NOT NULL,' JOIN #MainCategories as mcf ON mc.MainCategoryName COLLATE DATABASE_DEFAULT = mcf.MainCategory COLLATE DATABASE_DEFAULT',' ')

,IIF(@SecondaryCategories IS NOT NULL,' JOIN #SecondaryCategories as scf ON sc.SecondaryCategoryName COLLATE DATABASE_DEFAULT   = scf.SecondaryCategory COLLATE DATABASE_DEFAULT ',' ')

,IIF(@DeviceModels IS NOT NULL,' JOIN #DeviceModels as dm ON itm.DeviceModel COLLATE DATABASE_DEFAULT = dm.DeviceModel COLLATE DATABASE_DEFAULT ',' ')

,'

WHERE op.OrderOverallStatusId IN(',@StatusesForOrders,') 

'

,IIF(@ExcludeAwaitingCollectionOrders = 1,'AND NOT EXISTS (SELECT 1 FROM #AwaitingCollectionOrders as f WHERE f.OrderWorkPlanId = op.OrderWorkPlanId)','')

,IIF(@OrderNumber IS NOT NULL,'AND op.OrderNumber = TRIM('''+@OrderNumber+''')',' ')

,IIF(@DeviceManufacturer IS NOT NULL,'AND itm.OrdersDeviceManufacturer LIKE ''%'+@DeviceManufacturer+'%''',' ')

,CASE WHEN @ExtIntFilter IS NOT NULL THEN ' AND od.IsInHouse='+CAST(@ExtIntFilter as NVARCHAR(MAX))+' 'ELSE ' ' END
/* The packing team works from the delivery note, so an item without one has nothing
   to pack against. Scoped to @Page='packing' so no other screen changes. */
,CASE WHEN @Page = N'packing'
      THEN ' AND NULLIF(LTRIM(RTRIM(itm.ShippingDoc)),'''') IS NOT NULL '
      ELSE ' ' END

 ,CASE WHEN @GlobalSearch IS NOT NULL THEN ' AND CONCAT(op.OrderNumber,opt.OrdersProductTypeName,mc.MainCategoryName,sc.SecondaryCategoryName,itm.SerialNumber,itm.AdditionalDeviceNumber,itm.DeviceModel,itm.MbaReportNumber,itm.OrdersDeviceManufacturer,cals.[StatusDescriptionHEB],c.CustomerName,cbl.Calibrators) LIKE N''%'+ @GlobalSearch +'%'''ELSE ' ' END

,  'ORDER BY ' , @OrderBy , CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END , ' OFFSET ',(@PageNumber -1) * @RowsOfPage,' ROWS FETCH NEXT ', @RowsOfPage ,'ROWS ONLY OPTION(RECOMPILE); ')



PRINT @sql

EXEC sp_executesql @sql



END

