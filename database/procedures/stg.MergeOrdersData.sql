-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- Mirrors the deployed definition, regenerated 2026-08-23 (identical on STAGE and PROD, 2026-12-06),
-- plus MBA-1073 (cancelled service calls). Redeploy after editing.
-- MBA-940: no longer carries the special-care type into OrderDetails - every staged row had it NULL
-- (PROD 0 of 1,002, 2026-12-13). Deploy before the column is dropped from either table.
-- MBA-1030: items with a dbo.CalibrationReportRevision keep their corrected SerialNumber and
-- NextCalibrationDate. Deploy dbo.CalibrationReportRevision FIRST, or every hourly sync fails (208).
-- Deploy dbo.PriorityCancelledServiceCalls, dbo.ReconcileCancelledServiceCallsLog and
-- dbo.ReconcileCancelledServiceCalls FIRST: the MERGEs below read the table, so without it every
-- hourly sync fails. Holds Hebrew literals: deploy with Invoke-CalibratorStageSqlFile.ps1 / the prod
-- deploy script, or sqlcmd -f 65001, never plain sqlcmd -i.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 02/04/2025
-- Description:	Merge orders data from amaba
-- JiraLink: 
-- =============================================
CREATE OR ALTER PROCEDURE [stg].[MergeOrdersData]
AS
BEGIN

SET NOCOUNT ON;
DECLARE @ReturnCutoff DATE = DATEADD(DAY, -100, dbo.fnIsraelToday());  /* MBA-1020: Israel's today, read once */

/*Clean-up Main categories*/

UPDATE t
SET MainCategorySourceId =
    CASE LTRIM(RTRIM(t.MainCategorySourceId))
        WHEN N'אורך'                    THEN N'אורך וזווית'
        WHEN N'אורך מדוייקים'           THEN N'אורך וזווית'
        WHEN N'אל חמה'                  THEN N'NA'
        WHEN N'אלקטרוניקה'              THEN N'אלקטרוניקה'
        WHEN N'בדיקות דגם'              THEN N'NA'
        WHEN N'גלאי גזים'               THEN N'גזים'
        WHEN N'גפן'                     THEN N'NA'
        WHEN N'זמן'                     THEN N'זמן'
        WHEN N'טמפרטורה'                THEN N'טמפרטורה ולחות'
        WHEN N'כח'                      THEN N'כוח'
        WHEN N'לחות'                    THEN N'טמפרטורה ולחות'
        WHEN N'לחץ'                     THEN N'לחץ'
        WHEN N'ללא מחלקה'               THEN N'NA'
        WHEN N'מאגנוס'                  THEN N'אלקטרוניקה'
        WHEN N'מדידים'                  THEN N'אורך וזווית'
        WHEN N'מהירות אוויר'            THEN N'מהירות אוויר'
        WHEN N'מומנט'                   THEN N'מומנט'
        WHEN N'מכונות'                  THEN N'NA'
        WHEN N'מסה'                     THEN N'מסה'
        WHEN N'מקבילונים'               THEN N'אורך וזווית'
        WHEN N'נפח'                     THEN N'נפח'
        WHEN N'סיבוב'                   THEN N'אורך וזווית'
        WHEN N'ספיקה'                   THEN N'ספיקה'
        WHEN N'קבלני משנה'              THEN N'NA'
        WHEN N'קבלני משנה כללי'         THEN N'NA'
        WHEN N'קושי'                    THEN N'קשיות'
        WHEN N'רדיומטריה ופוטומטריה'    THEN N'רדיומטריה'
        WHEN N'שירותי איכות ורגולציה'   THEN N'NA'
        WHEN N'תעשיה אוירית'            THEN N'NA'
        ELSE t.MainCategorySourceId
    END
FROM [stg].[stg_Orders] AS t;



DROP TABLE IF EXISTS #OrderStatus
CREATE TABLE #OrderStatus
(
StatusId INT NOT NULL,
CodeINT INT,
StatusType NVARCHAR(50)COLLATE Latin1_General_100_CI_AI_SC,
Code NVARCHAR(255) COLLATE Latin1_General_100_CI_AI_SC,
StatusDescriptionENG NVARCHAR(255) COLLATE Latin1_General_100_CI_AI_SC
)
INSERT #OrderStatus (StatusId,CodeINT,StatusType,Code,StatusDescriptionENG)
SELECT s.StatusId, TRY_CAST(s.Code AS INT) as CodeINT, sc.StatusDescriptionENG as StatusType, s.Code ,s.StatusDescriptionENG
FROM [dbo].[Statuses] as s
JOIN [dbo].[StatusesCategories] as sc ON s.StatusCategoryId = sc.StatusCategoryId
WHERE sc.StatusDescriptionENG IN('OrderStatus','ReportStatus','CalibrationStatuses')

DECLARE @InintialOrderStatus INT  
SELECT @InintialOrderStatus = StatusId FROM #OrderStatus as os WHERE os.StatusType = N'OrderStatus' AND os.StatusDescriptionENG = 'WaitingForCalibration'

MERGE INTO [dbo].[OrderWorkPlans] AS dest
USING (
SELECT DISTINCT
	     o.ORDNAME as [OrderNumber]
		,o.OpenDate as [WorkPlanOpenDate]
		,SYSUTCDATETIME() AS [CreatedDate]
		,0 as [UpdateUserID]
		,0 as [CreatedByUserId]
		,0 as [IsCancelled]
		,c.[CustomerId]
		,NULL as [Notes]
		,ss.[SourceId]
		,@InintialOrderStatus as OrderOverallStatusId
		,IIF(LEN(o.[ShipTypeDesc]) > 1,o.[ShipTypeDesc],NULL) as [ShipTypeDesc]
		,o.SourceOrderId as [OrderSourceId]
		FROM [stg].[stg_Orders] as o
	JOIN [dbo].[Source] as ss ON o.[SourceSystem] = ss.SourceName
    LEFT JOIN [dbo].[Customers] as c ON c.CustomerIdFromSource = o.CustomerSourceId AND c.SourceId = ss.SourceId AND c.IsDeleted = 0
	/* MBA-1073: a cancelled service call does not make an order on its own (see the items MERGE). */
	WHERE NOT EXISTS (SELECT 1 FROM [dbo].[PriorityCancelledServiceCalls] AS cx WHERE cx.Doc = o.Doc)
	) AS source
	ON dest.[OrderSourceId] = source.[OrderSourceId] AND dest.[SourceId] = source.[SourceId]
WHEN NOT MATCHED BY TARGET
	THEN
		INSERT (
             [OrderNumber]
			,[WorkPlanOpenDate]
			,[CreatedDate]
			,[CreatedByUserId]
			,[UpdateUserID]
			,[IsCancelled]
			,[Notes]
			,[OrderSourceId]
			,[SourceId]
			,[CustomerId]
			,[OrderOverallStatusId]
			,[ShipTypeDesc]
			)
		VALUES (
			 source.[OrderNumber]
			,source.[WorkPlanOpenDate]
			,source.[CreatedDate]
			,source.[CreatedByUserId]
			,source.[UpdateUserID]
			,source.[IsCancelled]
			,source.[Notes]
			,source.[OrderSourceId]
			,source.[SourceId]
			,source.[CustomerId]
			,source.[OrderOverallStatusId]
			,source.[ShipTypeDesc]

			);


MERGE INTO [dbo].[OrderDetails] AS dest
USING (
	SELECT DISTINCT
	    wp.[OrderWorkPlanId]
		,CASE
			WHEN RIGHT(o.[PartName], 2) IN ('-7','-8','-9') AND TRY_CAST(RIGHT(o.[PartName], 2) AS INT) IS NOT NULL THEN 0 
			WHEN RIGHT(o.[PartName], 2) IN ('-3','-0','-1') AND TRY_CAST(RIGHT(o.[PartName], 2) AS INT) IS NOT NULL THEN 1 --10 should be external 
		ELSE NULL END  as [IsInHouse]
		,o.[PartName]
		--,o.[KLINE]
		,o.[PART]
		,SYSUTCDATETIME() as [CreatedDate]
		,SYSUTCDATETIME() as [UpdatedDate]
		,0 as [CreatedByUserId]
		,0 as [UpdateUserID]
		,o.OrderLineCnt
		,pt.OrdersProductTypeId
		,o.DeviceType 
		,o.OrderDetailId as OrderDetailSourceId
		,o.VPRICE	
		,o.PRICE
		,mc.[ID] as [MainCategoryId]
		,sc.ID as [SecondaryCategoryId]
		,o.[CustomerPackingExists]
	    ,o.[PackageLocation]
		,cs.CustomerSiteId
	FROM [stg].[stg_Orders] as o
	JOIN [dbo].[Source] as s ON o.SourceSystem = s.SourceName
	JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderSourceId = o.SourceOrderId AND o.SourceSystem = s.SourceName
	LEFT JOIN [dbo].[OrdersProductTypes] as pt ON pt.OrdersProductTypeName = o.DeviceType and pt.IsDeleted = 0
	LEFT JOIN [dbo].[MainCategories] as mc ON o.MainCategorySourceId = mc.MainCategoryName and mc.IsDeleted = 0
	LEFT JOIN [dbo].[SecondaryCategories] as sc ON o.SecondCategorySourceId = sc.SecondaryCategoryName and sc.IsDeleted = 0
    LEFT JOIN [dbo].[Customers] as c ON c.CustomerIdFromSource = o.CustomerSourceId AND c.SourceId = s.SourceId AND c.IsDeleted = 0
	LEFT JOIN [dbo].[CustomerSites] as cs ON c.CustomerId = cs.CustomerId AND cs.CustomerSiteCode = o.[DESTCODE] AND cs.IsDeleted = 0
	/* MBA-1073: a cancelled service call does not make an order line on its own; when its
	   replacement sits on another line, the cancelled call's line would stay with no device. */
	WHERE NOT EXISTS (SELECT 1 FROM [dbo].[PriorityCancelledServiceCalls] AS cx WHERE cx.Doc = o.Doc)
	) AS source
	ON dest.[OrderWorkPlanId] = source.[OrderWorkPlanId] AND source.OrderDetailSourceId = dest.[OrderDetailSourceId] 
WHEN MATCHED AND
	(
		  COALESCE(dest.[IsInHouse],0) <> COALESCE(source.[IsInHouse],0)
		OR COALESCE(dest.[OrderLineCnt],0) <> COALESCE(source.[OrderLineCnt],0)
		OR COALESCE(dest.OrdersProductTypeId,0) <> COALESCE(source.[OrdersProductTypeId],0)
		OR COALESCE(dest.[PART],0) <> COALESCE(source.[PART],0)
		OR COALESCE(dest.[VPRICE],0) <> COALESCE(source.[VPRICE],0)
		OR COALESCE(dest.[PRICE],0) <> COALESCE(source.[PRICE],0)
		OR COALESCE(dest.[MainCategoryId],0) <> COALESCE(source.[MainCategoryId],0)
		OR COALESCE(dest.[SecondaryCategoryId],0) <> COALESCE(source.[SecondaryCategoryId],0)
		OR COALESCE(dest.[CustomerPackingExists],0) <> COALESCE(source.[CustomerPackingExists],0) 
		OR COALESCE(dest.[CustomerSiteId],0) <> COALESCE(source.[CustomerSiteId],0)
		OR COALESCE(dest.[PackageLocation],'') <> COALESCE(source.[PackageLocation],'')
		OR COALESCE(dest.[PartName],'') <> COALESCE(source.[PartName],'')
	)
	THEN
		UPDATE
		SET  dest.[IsInHouse] = source.[IsInHouse]
			,dest.[UpdatedDate] = source.[UpdatedDate]
			,dest.[UpdateUserID] = source.[UpdateUserID]
			,dest.[OrderLineCnt] = source.[OrderLineCnt]
			,dest.[OrdersProductTypeId] = source.[OrdersProductTypeId]
			,dest.[PART] = source.[PART]
			,dest.[VPRICE] = source.[VPRICE]
			,dest.[PRICE] = source.[PRICE]
			,dest.[MainCategoryId] = source.[MainCategoryId]
			,dest.[SecondaryCategoryId] = source.[SecondaryCategoryId]
			,dest.[CustomerPackingExists] = source.[CustomerPackingExists]
			,dest.[CustomerSiteId] = source.[CustomerSiteId]
			,dest.[PackageLocation] = source.[PackageLocation]
			,dest.[PartName] = source.[PartName]

WHEN NOT MATCHED BY TARGET
	THEN
		INSERT (
			[OrderWorkPlanId]
			,[IsInHouse]
			,[PartName]
			--,[KLINE]
			,[CreatedDate]
			,[UpdatedDate]
			,[CreatedByUserId]
			,[UpdateUserID]
			,[OrderLineCnt]
			,[OrdersProductTypeId]
			,[PART]
			,[OrderDetailSourceId]
			,[VPRICE]	
			,[PRICE]
			,[MainCategoryId]
			,[SecondaryCategoryId]
			,[CustomerPackingExists]
			,[CustomerSiteId]
			,[PackageLocation]
			)
		VALUES (
			 source.[OrderWorkPlanId]
			,source.[IsInHouse]
			,source.[PartName]
		--	,source.[KLINE]
			,source.[CreatedDate]
			,source.[UpdatedDate]
			,source.[CreatedByUserId]
			,source.[UpdateUserID]
			,source.[OrderLineCnt]
			,source.[OrdersProductTypeId]
			,source.[PART]
			,source.[OrderDetailSourceId]
			,source.[VPRICE]	
			,source.[PRICE]
			,source.[MainCategoryId]
			,source.[SecondaryCategoryId]
			,source.[CustomerPackingExists]
			,source.[CustomerSiteId]
			,source.[PackageLocation]
			);

	/* ---------------------------------------------------------------------------------------
	   MBA-1073: move device rows off cancelled Priority service calls, and refresh the list of
	   cancelled calls the MERGE below filters on. Runs AFTER the OrderDetails MERGE (a replacement
	   may sit on a line created just above) and BEFORE the items MERGE, so a row repointed to its
	   replacement is matched by it instead of being duplicated.
	   TRY/CATCH: if Priority cannot be read, the sync goes on and the filter uses the last list.
	   The procedure opens no transaction and leaves XACT_ABORT off, so its failure cannot doom one.
	   A failure is written to dbo.ReconcileCancelledServiceCallsLog (Error), so a link that stays
	   down is visible; the log write itself can never stop the sync.
	   --------------------------------------------------------------------------------------- */
	BEGIN TRY
		EXEC dbo.ReconcileCancelledServiceCalls @Apply = 1, @Quiet = 1;
	END TRY
	BEGIN CATCH
		BEGIN TRY
			IF XACT_STATE() <> -1
				INSERT INTO dbo.ReconcileCancelledServiceCallsLog (Error)
				VALUES (LEFT(CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE()), 4000));
		END TRY
		BEGIN CATCH
			/* the log must never be what stops the sync */
		END CATCH
	END CATCH

MERGE INTO [dbo].[OrderDetailsItems] AS dest
USING (
	SELECT DISTINCT
	     o.[SerialNumber]
		,od.OrderDetailId
		,o.[ManufacturerNumber]
		,REVERSE(o.[Devicemodel]) as [DeviceModel]
		,o.[InHouse] as [IsInHouse]
		,o.[PartName]
		,o.[MbaReportNumber]
		,c.[CustomerId]
		,o.[KLINE]
		,o.[SERN]
	    ,o.[ProductLocation]
		,NULL AS [StatusId]
		,SYSUTCDATETIME() as [CreatedDate]
		,SYSUTCDATETIME() as [UpdatedDate]
		,0 as [CreatedByUserId]
		,0 as [UpdateUserID]
		,o.[Doc]
		,o.[NextCalibrationDate]
		,o.AdditionalDeviceNumber
		,NULL /*o.CalibDate*/ as [ActualCalibrationDate]
		--,os.StatusId as CalibrationReportStatusId
		--,IIF(os2.Code <> N'CO',os2.StatusId,-1) as CalibrationStatusId
		,NULL AS CustomerReceivingDate
		,IIF(LEN(o.ShippingDoc) > 1,o.ShippingDoc,NULL) as ShippingDoc
		,IIF(LEN(o.ShippingAddress) > 1,o.ShippingAddress,NULL) as  ShippingAddress
		,o.DOC_N
	    /* MBA-1020: the 100-day window in Israel calendar days; both are calendar dates */
	    ,IIF(o.[ActualReturnDate] > @ReturnCutoff,o.[ActualReturnDate],NULL) as [ActualReturnDate]
	    ,IIF(o.[ExpectedReturnDate] > @ReturnCutoff,o.[ExpectedReturnDate],NULL) as [ExpectedReturnDate]
		,o.OrdersDeviceManufacturer
	FROM [stg].[stg_Orders] as o
	JOIN [dbo].[Source] as s ON o.SourceSystem = s.SourceName
	JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderSourceId = o.SourceOrderId
	JOIN [dbo].[OrderDetails] as od ON wp.[OrderWorkPlanId] = od.[OrderWorkPlanId] AND od.OrderDetailSourceId = o.OrderDetailId
	LEFT JOIN [dbo].[Customers] as c ON c.CustomerIdFromSource = o.CustomerSourceId AND c.SourceId = s.SourceId and c.IsDeleted = 0
	--LEFT JOIN #OrderStatus AS os ON o.CurrentCalibrationStatus = os.Code AND os.StatusType = N'ReportStatus'
	--LEFT JOIN #OrderStatus AS os2 ON o.CurrentCalibrationStatus = os2.Code AND os2.StatusType = N'CalibrationStatuses'
	WHERE o.OrderDetailId IS NOT NULL AND o.Doc IS NOT NULL
	  /* MBA-1073: the source view does not filter cancelled service calls; importing one listed
	     the device twice (14 on PROD, 2026-12-06) or kept a row on the dead call. */
	  AND NOT EXISTS (SELECT 1 FROM [dbo].[PriorityCancelledServiceCalls] AS cx WHERE cx.Doc = o.Doc)
	) AS source
	ON dest.OrderDetailId = source.OrderDetailId AND source.[Doc] = dest.[Doc]
  WHEN MATCHED
        AND (
		-- change-detection corrected 2026-08-23: every predicate below is '<>', the group closes
		-- at the END of the list, and dest.[Doc] = source.[Doc] is gone because the MERGE ON
		-- clause already requires it — as a predicate it was always TRUE and on its own forced
		-- an UPDATE of every matched row on every run.
		-- MBA-1073 (2026-12-06): the same was still true through two more terms. UpdatedDate was
		-- compared with source GETDATE() and UpdateUserID with 0 - outputs, not inputs - so every
		-- matched row was rewritten every hour (PROD: all 200 in-window rows within 2 hours). Gone.
		-- ActualCalibrationDate and CustomerReceivingDate are gone from the test and the SET too:
		-- the source feeds NULL for both, so each run wiped the calibration date the wizard saves
		-- (dbo.AssignProductIdentificationData) and the receiving date the 02:00
		-- dbo.RefreshPackingDataFromPriority job fills in (PROD: 0 of 200 in-window rows had either,
		-- against 10,954 of 10,969 out of window with a receiving date). New rows still start NULL.
		-- UpdateUserID is insert-only for the same reason: it is the app's "who edited this row",
		-- and the sync set it to 0 on every real Priority change. UpdatedDate is still set then.
		-- MBA-1030 (2026-12-15): a report that was reissued, or is being reissued
		-- (dbo.CalibrationReportRevision Open/Issued), keeps the serial number and next calibration
		-- date the calibrator corrected; the hourly run reverted them to Priority's within the hour.
		-- Priority's copy is corrected by hand (Jira 38959). Neither the test nor the SET takes them.
		   (COALESCE(dest.[SerialNumber],'') <> COALESCE(source.[SerialNumber],'')
		    AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision] AS rv WHERE rv.OrderDetailId = dest.OrderDetailId AND rv.OrderDetailsItemId = dest.OrderDetailsItemId AND rv.[Status] IN (N'Open', N'Issued')))
		OR COALESCE(dest.[ManufacturerNumber],'') <> COALESCE(source.[ManufacturerNumber],'')
		OR COALESCE(dest.[DeviceModel],'') <> COALESCE(source.[DeviceModel],'')
		OR COALESCE(dest.[MbaReportNumber],'') <> COALESCE(source.[MbaReportNumber],'')
		OR COALESCE(dest.[ProductLocation],'') <> COALESCE(source.[ProductLocation],'')
		OR (COALESCE(dest.[NextCalibrationDate],'1900-01-01') <> COALESCE(source.[NextCalibrationDate],'1900-01-01')
		    AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision] AS rv WHERE rv.OrderDetailId = dest.OrderDetailId AND rv.OrderDetailsItemId = dest.OrderDetailsItemId AND rv.[Status] IN (N'Open', N'Issued')))
		OR COALESCE(dest.[AdditionalDeviceNumber],'') <> COALESCE(source.[AdditionalDeviceNumber],'')
		OR COALESCE(dest.[ShippingDoc],'') <> COALESCE(source.[ShippingDoc],'')
		OR COALESCE(dest.[ShippingAddress],'') <> COALESCE(source.[ShippingAddress],'')
		OR COALESCE(dest.[DOC_N],0) <> COALESCE(source.[DOC_N],0)
		OR COALESCE(dest.[ActualReturnDate],'1900-01-01') <> COALESCE(source.[ActualReturnDate],'1900-01-01')
		OR COALESCE(dest.[ExpectedReturnDate],'1900-01-01') <> COALESCE(source.[ExpectedReturnDate],'1900-01-01')
		)


	THEN
		UPDATE
		SET  dest.[SerialNumber] = IIF(EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision] AS rv WHERE rv.OrderDetailId = dest.OrderDetailId AND rv.OrderDetailsItemId = dest.OrderDetailsItemId AND rv.[Status] IN (N'Open', N'Issued')), dest.[SerialNumber], source.[SerialNumber])
			,dest.[ManufacturerNumber] = source.[ManufacturerNumber]
			,dest.[DeviceModel] = source.[DeviceModel]
			,dest.[MbaReportNumber] = source.[MbaReportNumber]
			,dest.[UpdatedDate] = source.[UpdatedDate]
			,dest.[ProductLocation] = source.[ProductLocation]
			,dest.[Doc] = source.[Doc]
			,dest.[NextCalibrationDate] = IIF(EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision] AS rv WHERE rv.OrderDetailId = dest.OrderDetailId AND rv.OrderDetailsItemId = dest.OrderDetailsItemId AND rv.[Status] IN (N'Open', N'Issued')), dest.[NextCalibrationDate], source.[NextCalibrationDate])
			,dest.[AdditionalDeviceNumber] = source.[AdditionalDeviceNumber]
			--,dest.[CalibrationReportStatusId] = IIF(dest.[UpdateUserID] = 0,source.[CalibrationReportStatusId],dest.[CalibrationReportStatusId])
		   -- ,dest.[CalibrationStatusId] = IIF(dest.[UpdateUserID] = 0 and source.CalibrationStatusId > 0,source.CalibrationStatusId,dest.CalibrationStatusId) -- Calibration status can not be delivered, but on source report and calibration statuses same column 
		    ,dest.[ShippingDoc] = source.[ShippingDoc]
		    ,dest.[ShippingAddress] = source.[ShippingAddress]
			,dest.[DOC_N] = source.[DOC_N]
			,dest.[ActualReturnDate] = source.[ActualReturnDate]
			,dest.[ExpectedReturnDate] = source.[ExpectedReturnDate]
			
WHEN NOT MATCHED BY TARGET
	THEN
		INSERT (
			[OrderDetailId]
			,[SerialNumber]
			,[ManufacturerNumber]
			,[DeviceModel]
			,[MbaReportNumber]
			,[CreatedDate]
			,[UpdatedDate]
			,[CreatedByUserId]
			,[UpdateUserID]
			,[SERN]
			,[ProductLocation]
			,[Doc]
			,[NextCalibrationDate]
			,[AdditionalDeviceNumber]
			,[ActualCalibrationDate]
		--	,[CalibrationReportStatusId]
		--  ,[CalibrationStatusId]
		    ,[CustomerReceivingDate]
		    ,[ShippingDoc]
		    ,[ShippingAddress]
			,[DOC_N]
			,[ActualReturnDate]
			,[ExpectedReturnDate]
			,[OrdersDeviceManufacturer]
			)
		VALUES (
			 source.[OrderDetailId]
			,source.[SerialNumber]
			,source.[ManufacturerNumber]
			,source.[DeviceModel]
			,source.[MbaReportNumber]
			,source.[CreatedDate]
			,source.[UpdatedDate]
			,source.[CreatedByUserId]
			,source.[UpdateUserID]
			,source.[SERN]
			,source.[ProductLocation]
			,source.[Doc]
			,source.[NextCalibrationDate]
			,source.[AdditionalDeviceNumber]
			,source.[ActualCalibrationDate]
		--	,source.[CalibrationReportStatusId]
		--  ,NULLIF(source.[CalibrationStatusId],-1)
		    ,source.[CustomerReceivingDate]
		    ,source.[ShippingDoc]
		    ,source.[ShippingAddress]
			,source.[DOC_N]
			,source.[ActualReturnDate]
			,source.[ExpectedReturnDate]
			,source.[OrdersDeviceManufacturer]
			);

			

	/* ---------------------------------------------------------------------------------------
	   Top up the Priority CRM cache (dbo.CrmCatalogText / CrmDeviceText / CrmPartInfo) for any
	   PART/SERN this sync just introduced. Hooked here on purpose: this sync is what creates new
	   keys, so the cache cannot drift and needs no SQL Agent job (the app login is db_owner on
	   Calibrator but has no server-level rights, so it cannot create one).
	   Incremental mode costs ~0.1s and issues NO linked-server traffic when nothing is new.
	   TRY/CATCH: a CRM top-up must never fail the order sync.
	   --------------------------------------------------------------------------------------- */
	BEGIN TRY
		EXEC dbo.RefreshCrmTextCache @IncrementalOnly = 1;
		/* Re-derive device categories from the Priority family. Must run AFTER the cache top-up
		   (it reads dbo.CrmPartInfo) and after the MERGEs above, which write MainCategoryId back
		   from staging for the rows in the rolling window and would otherwise undo the derivation
		   on exactly those rows. */
		EXEC dbo.ApplyPartFamilyCategories;
	END TRY
	BEGIN CATCH
		/* swallowed on purpose - see above */
	END CATCH
END
