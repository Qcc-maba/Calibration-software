SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.ThrowIfReportResultsLocked                                                      MBA-1030
    ---------------------------------------------------------------------------------------------
    Refuses a write to a report's calibration results while the report is being reissued.

    MBA-1030: "The calibrator cannot change the calibration results (locked for editing). The
    calibrator can change the tolerance ... serial number and expiry date." Until now nothing on the
    server locked a report's results at all - not even after it was signed. While a report has an
    Open dbo.CalibrationReportRevision, every procedure that writes its results calls this first:

        dbo.AssignMeasurmentPointsToOrderDetailsItems     (values compared; tolerance may change)
        dbo.AssignMeasurmentPointsToOrderDetailsItemsV2   (values compared; tolerance/serial may change)
        dbo.AssignMeasurmentPointsToCalibrationCycle
        dbo.AddCalibrationCycle, dbo.DeleteCalibrationCycle
        dbo.SaveCalibrationCycleMarkers, dbo.MoveCalibrationCycleMarkers
        dbo.SaveCalibrationCycleSettings / ...SecondarySettings (all but the tolerance fields)

    The point writers call it only for the reports whose values actually change, so re-saving a
    sensors table with a new tolerance goes through.

    Pass one report (@OrderDetailsItemId) or several (@OrderDetailsItemIds, comma separated).
    Nothing is returned when none is locked.

    55001  the results of a report under correction cannot change
*/
CREATE OR ALTER PROCEDURE dbo.ThrowIfReportResultsLocked
    @OrderDetailsItemId  INT           = NULL,
    @OrderDetailsItemIds NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Locked NVARCHAR(400) =
        (SELECT STRING_AGG(dbo.fnReportNumberWithUpdate(
                               COALESCE(NULLIF(r.BaseMbaReportNumber, N''), CAST(r.OrderDetailsItemId AS NVARCHAR(20))),
                               r.UpdateLevel), N', ')
         FROM dbo.CalibrationReportRevision AS r
         WHERE r.Status = N'Open'
           AND (r.OrderDetailsItemId = @OrderDetailsItemId
                OR r.OrderDetailsItemId IN (SELECT TRY_CONVERT(INT, LTRIM(RTRIM(value)))
                                            FROM STRING_SPLIT(@OrderDetailsItemIds, N','))));

    IF @Locked IS NOT NULL
    BEGIN
        DECLARE @Msg NVARCHAR(600) = CONCAT(
            N'The calibration results are locked while the report is being updated (', @Locked,
            N'). Only the tolerance, serial number, expiry date and report options can change.');
        THROW 55001, @Msg, 1;
    END
END
GO
