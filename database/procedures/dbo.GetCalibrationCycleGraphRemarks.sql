SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.GetCalibrationCycleGraphRemarks                                                   MBA-1148
    ---------------------------------------------------------------------------------------------
    Every live graph remark on the live cycles of one order line, in cycle order, then time order,
    then the order they were saved in. Written by dbo.SaveCalibrationCycleGraphRemarks; see
    dbo.CalibrationCycleGraphRemarks for what is stored.

    The times come back as text in UTC with the Z (MBA-1020), as dbo.GetCalibrationCycleMarkers
    returns its own, so the app matches each remark to its cycle by its start to the second.
    A remark of a deleted cycle is not returned. A line with no remarks returns no rows.
*/
CREATE OR ALTER PROCEDURE dbo.GetCalibrationCycleGraphRemarks
    @OrderDetailsItemId INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT r.CalibrationCycleGraphRemarkId,
           r.OrderDetailsItemId,
           CalibrationCycleStartDate = CONVERT(VARCHAR(23), r.CalibrationCycleStartDate, 126) + 'Z',
           RemarkTime = CONVERT(VARCHAR(23), r.RemarkTime, 126) + 'Z',
           r.RemarkValue,
           r.RemarkText
    FROM dbo.CalibrationCycleGraphRemarks AS r
    JOIN dbo.CalibrationCycles AS c
      ON c.OrderDetailsItemId = r.OrderDetailsItemId
     AND c.CalibrationCycleStartDate = r.CalibrationCycleStartDate
    WHERE r.OrderDetailsItemId = @OrderDetailsItemId
      AND r.IsDeleted = 0
      AND c.IsDeleted = 0
    ORDER BY r.CalibrationCycleStartDate, r.RemarkTime, r.CalibrationCycleGraphRemarkId;
END;
GO
