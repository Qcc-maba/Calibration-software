/*
    MeasurmentPointsToCalibrationCycles.MinValue / MaxValue                              MBA-1132
    ---------------------------------------------------------------------------------------------
    A cycle's saved point keeps the average of its master channel over the cycle's Calibration
    marker pair (MasterValue) and the spread (StabilityValue = max - min), but not the minimum and
    maximum themselves. The report's summary table shows Min / Max / Average per position, so a
    report could only be built from the station's full readings.

    Nofar, MBA-1132 comment 39440: when a line's readings cannot be brought back (page not on the
    calibration station, no recording on the station, connection lost), the report may still be
    built from the results already saved from the full readings, and the report approver must only
    ever see those saved results, never a recalculation. These two columns are what the saved
    results were missing:

        MinValue    lowest reading of the point's channel inside the Calibration marker pair
        MaxValue    highest reading, same window

    Same type as MasterValue (DECIMAL(18,6)), same rounding (the app rounds all three alike).
    NULL = not saved: every row written before this change, and a point the app had no result for.
    Lines saved before this change therefore cannot build their report off the station; expected.

    Written by dbo.AssignMeasurmentPointsToCalibrationCycle (JSON fields MinValue / MaxValue;
    omitted = NULL). Read by dbo.GetMeasurmentPointsForCalibrationCycle, which is SELECT * and needs
    no change. The order line's own points (dbo.MeasurmentPointsToOrderDetailsItems) are not touched.
    Idempotent; replay on either server.
*/
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.MeasurmentPointsToCalibrationCycles') AND name = 'MinValue')
    ALTER TABLE dbo.MeasurmentPointsToCalibrationCycles ADD MinValue DECIMAL(18,6) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.MeasurmentPointsToCalibrationCycles') AND name = 'MaxValue')
    ALTER TABLE dbo.MeasurmentPointsToCalibrationCycles ADD MaxValue DECIMAL(18,6) NULL;
GO
