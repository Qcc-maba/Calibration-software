SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.GetCustomerDashboardData                                                   MBA-865
    ---------------------------------------------------------------------------------
    The חזרה צפויה column is labelled *expected* return, but the procedure was
    returning ActualReturnDate. It now returns ExpectedReturnDate, and only for in-house
    (lab) calibration - for on-site work there is nothing to return, so it is NULL.

    The output alias stays ActualReturnDate on purpose: the front end already binds to it,
    and renaming would break the screen for no gain.

    2026-08-31 - MBA-943: the caller is a SET of customers, not one.
    ---------------------------------------------------------------------------------
    An e-mail address is a contact of several customers in 3,684 cases. The old rule took the
    lowest CustomerContactId, which for davide@iscar.co.il landed on ישקר בע"מ - a row with zero
    devices - while his 31 devices sat under three other ישקר entities. The dashboard was empty
    for 181 such addresses.

    #CustomerOrdersIds is now filled from dbo.GetPortalCustomerIds, so every screen that reads it
    covers all the caller's companies at once. Everything downstream already filters through that
    temp table, so this is the only place the scope is decided.

    Two further changes inside the dynamic SQL:

      * IsLatestOrder partitions by CustomerId + SerialNumber, not SerialNumber alone. 10 of 3,819
        serials exist under more than one customer; over a union, partitioning on the serial alone
        keeps the newest order and silently drops the other company's device.
      * CustomerName is carried through to the output, so a manager can tell which company each
        row belongs to. The front end has to render it (MBA-942).

    @SourceId is removed. It was assigned from the contact row and never read.

    2026-11-02 - MBA-1016: caller text no longer becomes part of the statement.
    ---------------------------------------------------------------------------------
    @GlobalSearch is the portal's dashboard search box and was pasted into the dynamic SQL
    between quotes. On STAGE a search for O'Brien failed with error 102, and a lone ' with
    error 105 - and 100 characters were enough to close the statement and run another one
    under the app's login, past the per-customer scope above (SEC-15).

      * The search text, page number and page size are now sp_executesql parameters.
      * @OrderBy is looked up in the list of output columns and only the listed name, quoted,
        reaches the statement. Anything else sorts by CalibratioinDate instead of failing.

    Output, paging, NULL = no search, and LIKE wildcards in the search text behave as before.

    2026-11-29 - MBA-1063: the query no longer stops at 4000 characters.
    ---------------------------------------------------------------------------------
    @sql is NVARCHAR(MAX), but what was assigned to it was not: CONCAT of non-MAX arguments
    returns at most 4000 characters, and so does the + chain of literals that forms its first
    argument. Both cut without an error. With a search the query is about 3925 characters with
    LF line endings and 4009 with CRLF, so a CRLF deploy lost the end of the statement and every
    search failed with error 137, Must declare the scalar variable "@Row...".

    The first operand of that + chain is now CAST(N'' AS NVARCHAR(MAX)), so the chain and the
    CONCAT around it are both MAX. A separate first CONCAT argument would not have been enough:
    the chain is evaluated before CONCAT sees it. Test-CustomerPortalReads.sql case R8 pads the
    query past 4000 characters and must pass whatever the line endings are.

    Also in MBA-1063: the fallback status for an empty StatusDescriptionHEB was Hebrew inside the
    varchar literal, which this database's Latin collation turns into ?? ???? ????? when the
    procedure parses it. It is now spliced in as its own N'' literal, the way the other Hebrew
    strings in the query already are. No item on STAGE or PROD reached that branch on 2026-11-29.

    2026-12-29 - MBA-918: the waiting-for-calibration card also counts AwaitingCalibration.
    2026-12-29 - MBA-918 (review of #179): the four counts and ItemsCount are grand totals - OVER(),
                 not OVER(ORDER BY DeviceStatus), a running total by status text. The app reads them
                 from the first row, which held the full total only while every device shared one
                 label; the waiting card's two labels split them.
    ---------------------------------------------------------------------------------
    A received device is now set to AwaitingCalibration (dbo.ApplyReceivedDeviceStatus), whose
    label differs from WaitingForCalibration's, the text this card counted, and which a device
    with no status still falls back to. The card counts both labels, so a device does not drop
    out of it when the hourly sync gives it a status.
*/
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 26/02/2026
-- Description:	Get customer dashboad data
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[GetCustomerDashboardData]
@PageNumber AS INT = 1,                  -- Resulting page for pagination, starting in 1
@RowsOfPage AS INT = 50,                 -- Result page size
@OrderBy AS NVARCHAR(MAX) = 'CalibratioinDate',      -- OrderBy column
@OrderByAsc AS BIT = 0,                  -- OrderBy direction (ASC/DESC)
@LoggedInUserEmail NVARCHAR(100),
@GlobalSearch NVARCHAR(200) = NULL
AS

DROP TABLE IF EXISTS #CustomerOrdersIds
CREATE TABLE #CustomerOrdersIds
(
OrderWorkPlanId INT NOT NULL
)

/* MBA-943: every company this caller belongs to that holds devices - see dbo.GetPortalCustomerIds. */
INSERT #CustomerOrdersIds(OrderWorkPlanId)
SELECT wp.OrderWorkPlanId
FROM [dbo].[OrderWorkPlans] as wp
JOIN dbo.GetPortalCustomerIds(@LoggedInUserEmail) as mine ON mine.CustomerId = wp.[CustomerId]

/* MBA-1016: only a column name from this list reaches the statement, never the caller's text.
   Keep it in step with the final SELECT of @sql below: a column missing here sorts by CalibratioinDate, silently. */
DECLARE @SortColumn SYSNAME =
COALESCE(
(SELECT c.Name
 FROM (VALUES (N'DeviceStatus'),(N'CalibratioinDate'),(N'NextCalibrationDate'),(N'CalibratioinLocation')
             ,(N'DeviceDescription'),(N'SerialNumber'),(N'ActualReturnDate'),(N'CalibratorId')
             ,(N'CalibratorFirstName'),(N'CalibratorLastName'),(N'CalibratorPhoneNumber')
             ,(N'CalibratorAssigmentDate'),(N'CustomerName'),(N'OverallDevicesCount'),(N'ExpiredevicesCount')
             ,(N'CalibratedDevicesCount'),(N'DevicesWaitingForCalibrationCount'),(N'ItemsCount')) as c(Name)
 WHERE c.Name = LTRIM(RTRIM(@OrderBy)))
,N'CalibratioinDate')

DECLARE @sql NVARCHAR(MAX) =
CONCAT(
/* MBA-1063: MAX from the first operand on - see the header. */
CAST(N'' AS NVARCHAR(MAX)) + '
;WITH ds
AS
(
SELECT
COALESCE(clst.StatusDescriptionHEB,N'''+N'מחכה לכיול'+''') as DeviceStatus
,itm.ActualCalibrationDate as CalibratioinDate
,itm.NextCalibrationDate
,od.OrderWorkPlanId
,IIF(od.IsInHouse = 1,N'''+N'מעבדה'+''',N'''+N'לקוח'+''') as CalibratioinLocation
,pt.OrdersProductTypeName as DeviceDescription
,itm.SerialNumber
,IIF(od.IsInHouse = 1, itm.ExpectedReturnDate, NULL) as ActualReturnDate
,od.CalibratorId
,u.FirstName as CalibratorFirstName
,u.LastName as CalibratorLastName
,u.Phone as CalibratorPhoneNumber
,ctwp.AssigmentDate as CalibratorAssigmentDate
,c.CustomerName as CustomerName
,ROW_NUMBER() OVER( PARTITION BY wp.[CustomerId], itm.SerialNumber ORDER BY wp.OrderWorkPlanId DESC) as IsLatestOrder
FROM
[dbo].[OrderWorkPlans] as wp
JOIN #CustomerOrdersIds as f ON wp.OrderWorkPlanId = f.OrderWorkPlanId
JOIN [dbo].[OrderDetails] as od ON wp.OrderWorkPlanId = od.OrderWorkPlanId
/* MBA: a device in this portal is an OrderDetailsItems row - that is what the device list,
   the reports screen and the shipping screen all count. This join was LEFT, so an order
   line with no item still produced a row here and was counted on the status card: 9,014 of
   17,503 order lines on PROD have no item, and a customer whose lines are all like that saw
   a total of 1 device with every list empty and no way to reach it. */
JOIN [dbo].[OrderDetailsItems] as itm ON itm.OrderDetailId = od.OrderDetailId
LEFT JOIN [dbo].[Customers] as c ON wp.[CustomerId] = c.[CustomerId]
LEFT JOIN [dbo].[Statuses] as clst ON itm.[CalibrationStatusId] = clst.[StatusId]
LEFT JOIN [dbo].[MainCategories] as mcf ON od.MainCategoryId	= mcf.ID
LEFT JOIN [dbo].[Users] as u ON od.CalibratorId = u.[ID]
LEFT JOIN [dbo].[CalibratorsToWorkPlan] as ctwp ON ctwp.[OrderWorkPlanId] = wp.[OrderWorkPlanId] AND ctwp.[CalibratorId] = od.CalibratorId AND ctwp.IsDeleted = 0
LEFT JOIN [dbo].[SecondaryCategories] as scf ON od.SecondaryCategoryId = scf.ID
LEFT JOIN [dbo].[CustomerSites] as css ON css.CustomerSiteId = od.CustomerSiteId
LEFT JOIN [dbo].[OrdersProductTypes] as pt ON od.OrdersProductTypeId = pt.OrdersProductTypeId
),
devices_cnt
AS
(
SELECT
COALESCE(NULLIF(d.DeviceStatus,N''''),N'''+N'לא ניתן לקבוע'+''') as DeviceStatus
,d.CalibratioinDate
,d.NextCalibrationDate
,d.CalibratioinLocation
,d.DeviceDescription
,d.SerialNumber
,d.ActualReturnDate
,d.CalibratorId
,d.CalibratorFirstName
,d.CalibratorLastName
,d.CalibratorPhoneNumber
,d.CalibratorAssigmentDate
,d.CustomerName
,d.IsLatestOrder
,SUM(IIF(d.IsLatestOrder = 1,1,NULL)) OVER() as OverallDevicesCount
,SUM(IIF(d.IsLatestOrder = 1 AND COALESCE(d.CalibratioinDate,''1900-01-01'') <= @Today,1,NULL)) OVER() as ExpiredevicesCount
,COALESCE(SUM(IIF(d.IsLatestOrder = 1 AND d.CalibratioinDate > @Today,1,NULL)) OVER(),0) as CalibratedDevicesCount
,COALESCE(SUM(IIF(d.IsLatestOrder = 1 AND d.DeviceStatus IN (N'''+N'מחכה לכיול'+''',N'''+N'ממתין לכיול'+'''),1,NULL)) OVER(),0) as DevicesWaitingForCalibrationCount
FROM ds as d
)
/* MBA-1016: adding or renaming an output column? Update the @SortColumn allow-list too. */
SELECT
 ds.DeviceStatus
,ds.CalibratioinDate
,ds.NextCalibrationDate
,ds.CalibratioinLocation
,ds.DeviceDescription
,ds.SerialNumber
,ds.ActualReturnDate
,ds.CalibratorId
,ds.CalibratorFirstName
,ds.CalibratorLastName
,ds.CalibratorPhoneNumber
,ds.CalibratorAssigmentDate
,ds.CustomerName
,ds.OverallDevicesCount
,ds.ExpiredevicesCount
,ds.CalibratedDevicesCount
,ds.DevicesWaitingForCalibrationCount
,SUM(IsLatestOrder) OVER() as ItemsCount
FROM devices_cnt as ds
WHERE ds.IsLatestOrder = 1'
,CASE WHEN @GlobalSearch IS NOT NULL THEN ' AND CONCAT(ds.DeviceDescription,ds.SerialNumber,ds.CalibratorFirstName,ds.CalibratorLastName,ds.CalibratorPhoneNumber) LIKE N''%'' + @GlobalSearch + N''%'' ' ELSE ' ' END
,'ORDER BY ' , QUOTENAME(@SortColumn) , CASE WHEN @OrderByAsc = 1 THEN ' ASC' WHEN @OrderByAsc = 0 THEN ' DESC'  ELSE '' END , ' OFFSET (@PageNumber - 1) * @RowsOfPage ROWS FETCH NEXT @RowsOfPage ROWS ONLY OPTION(RECOMPILE); ')

/* MBA-1020: CalibratioinDate is a calendar date; it is compared with Israel's today, keeping the
   old days (a date at midnight was "< now" on its own day, so "<" became "<=" ). */
DECLARE @Today DATE = dbo.fnIsraelToday();
EXEC sp_executesql @sql
    ,N'@GlobalSearch NVARCHAR(200), @PageNumber INT, @RowsOfPage INT, @Today DATE'
    ,@GlobalSearch = @GlobalSearch, @PageNumber = @PageNumber, @RowsOfPage = @RowsOfPage, @Today = @Today
GO
