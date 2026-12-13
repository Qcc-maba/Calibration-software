/*
    dbo.GetPreviousThermocoupleType                                                      MBA-1038
    ---------------------------------------------------------------------------------------------
    The thermocouple type the same sensor was calibrated as last time, so page 1 can offer it when
    the sensor comes back. The calibrator sees it and saves it (or another type) through
    dbo.AssignProductIdentificationData; nothing is written here.

    "The same sensor" is the rule of dbo.GetPreviousCalibrationRemarks (MBA-831): the order line's
    serial number, on a line of the same customer (a serial typed without its customer prefix would
    otherwise match another customer's sensor). The source is the other live, uncancelled line of
    that customer with that serial that has a type and was calibrated last (ActualCalibrationDate,
    else when it was last updated).

    Nothing is returned - an answer, not an error - when the line already has a type, has no serial,
    has no single customer, or no earlier line of that sensor has a type. OrderDetailsItemId is not
    unique on its own (STAGE: 112 sits on two order lines); two different serials on the id return
    nothing rather than a guess, as in dbo.GetPreviousCalibrationRemarks.
*/
CREATE OR ALTER PROCEDURE dbo.GetPreviousThermocoupleType
    @OrderDetailsItemId INT
AS
BEGIN
    SET NOCOUNT ON;

    IF EXISTS (SELECT 1 FROM dbo.OrderDetailsItems
               WHERE OrderDetailsItemId = @OrderDetailsItemId AND IsDeleted = 0
                 AND ThermocoupleType IS NOT NULL)
        RETURN;

    DECLARE @Serial NVARCHAR(200);
    IF (SELECT COUNT(DISTINCT LTRIM(RTRIM(SerialNumber)))
        FROM dbo.OrderDetailsItems
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND IsDeleted = 0
          AND NULLIF(LTRIM(RTRIM(SerialNumber)), N'') IS NOT NULL) = 1
        SELECT TOP (1) @Serial = LTRIM(RTRIM(SerialNumber))
        FROM dbo.OrderDetailsItems
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND IsDeleted = 0
          AND NULLIF(LTRIM(RTRIM(SerialNumber)), N'') IS NOT NULL;

    IF @Serial IS NULL RETURN;

    DECLARE @Customer INT;
    IF (SELECT COUNT(DISTINCT wp.CustomerId)
        FROM dbo.OrderDetailsItems AS i
        JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
        JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
        WHERE i.OrderDetailsItemId = @OrderDetailsItemId AND i.IsDeleted = 0) = 1
        SELECT TOP (1) @Customer = wp.CustomerId
        FROM dbo.OrderDetailsItems AS i
        JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
        JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
        WHERE i.OrderDetailsItemId = @OrderDetailsItemId AND i.IsDeleted = 0;

    IF @Customer IS NULL RETURN;

    SELECT TOP (1)
           ThermocoupleType         = i.ThermocoupleType,
           SourceOrderDetailsItemId = i.OrderDetailsItemId,
           SourceReportNumber       = i.MbaReportNumber,
           SourceCalibrationDate    = COALESCE(i.ActualCalibrationDate, i.UpdatedDate, i.CreatedDate)
    FROM dbo.OrderDetailsItems AS i
    JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
    JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    JOIN dbo.ThermocoupleTypes AS t ON t.Code = i.ThermocoupleType AND t.IsActive = 1
    WHERE LTRIM(RTRIM(i.SerialNumber)) = @Serial
      AND wp.CustomerId = @Customer
      AND i.OrderDetailsItemId <> @OrderDetailsItemId
      AND i.IsDeleted = 0
      AND ISNULL(i.IsCancelled, 0) = 0
    ORDER BY COALESCE(i.ActualCalibrationDate, i.UpdatedDate, i.CreatedDate) DESC, i.OrderDetailsItemId DESC;
END;
GO
