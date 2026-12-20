/*
    MeasurmentPointsToOrderDetailsItems.PointSource                                       MBA-1039
    ---------------------------------------------------------------------------------------------
    Three screens write this one table, and each owns its own rows:

        PointSource 1 = the chamber diagram (sensor configuration, LoggerConfigScreen) through
                        dbo.AssignMeasurmentPointsToOrderDetailsItems: positions on the diagram
                    2 = the sensors table through dbo.AssignMeasurmentPointsToOrderDetailsItemsV2:
                        one row per reading, no name, at (0,0), usually NO_SENSOR / channel 99,
                        several on one sensor by design
                    3 = the sensors table's temperature ranges through dbo.SaveCalibrationFilterValueV2:
                        named after the value ("200"), at (0,0), channel 0, the lowest sensor id
                    NULL = not classified yet (rows written before this column); read as 1

    Until now nothing told them apart. The chamber screens read every row of a line as a position,
    so a line that has rows of the sensors flow (its category was switched, or both flows were
    used) showed them as points at (0,0) and sent them in every cycle save, where two of them on
    one sensor and channel are refused as a clash (MBA-522) the calibrator cannot find. And the
    chamber save soft-deleted or took over rows it did not write.

    Neither the name nor the position marks a row reliably (review of PR #146 / app #312): the
    range dialog's rows are named, dbo.BackfillMeasurementPointNames names every blank row, and
    PROD holds 12 chamber T-points at (0,0) on real channels (2026-12-20). So the writer says.
    Existing rows are classified once by dbo.ClassifyMeasurementPointSource (dry run by default).

    Written by the three procedures above on INSERT only: an update of a row by another screen
    (the sensors table re-saves every row of its line by id) keeps the row's source.
    Read by dbo.GetMeasurmentPointsForOrderDetail. No index: read per order line.
*/
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.MeasurmentPointsToOrderDetailsItems') AND name = 'PointSource')
    ALTER TABLE dbo.MeasurmentPointsToOrderDetailsItems ADD PointSource TINYINT NULL;
GO
IF OBJECT_ID('dbo.CK_MeasurmentPointsToOrderDetailsItems_PointSource', 'C') IS NULL
    ALTER TABLE dbo.MeasurmentPointsToOrderDetailsItems ADD CONSTRAINT CK_MeasurmentPointsToOrderDetailsItems_PointSource
        CHECK (PointSource IN (1, 2, 3));
GO
