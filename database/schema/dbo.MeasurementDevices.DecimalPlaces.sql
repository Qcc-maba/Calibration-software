/*
    MeasurementDevices / MeasurementDeviceRanges - DefaultDecimalPlaces, HighestDecimalPlaces  MBA-843
    ---------------------------------------------------------------------------------------------
    The supported resolution of a master instrument, as the number of decimal places a reading is
    shown with. It lives in the legacy registry, kyulan.dbo.tblInstr, as DefaultPrecision and
    HighestPrecision. A calibrator may raise a sensor's resolution in the data-logger definition,
    up to HighestDecimalPlaces.

    Why new columns and not the existing Resolution columns:
      - MeasurementDevices.Resolution is INT, NULL on all 2,715 active STAGE devices (2026-12-06),
        and dbo.GetAllCalibrationDevices returns it as COALESCE(Resolution, 60). Whatever 60 meant,
        it was not decimal places, so reusing the column would silently put two meanings on it.
        NULL on all 3,415 active PROD devices too (2026-12-06).
      - MeasurementDeviceRanges.Resolution is NUMERIC because it holds a step (0.1), not a count.
    Decimal places are a count, so they get columns whose name says so.

    Why on the ranges as well: kyulan keeps precision per instrument RECORD, and a merged
    temperature/humidity device (MBA-1019) was two records with different precision
    (21-420-1 = 1/2, 21-420-2 = 1/3). Each range keeps its own; the device row carries the
    Temperature range's, else the only range's - the same derivation as WorkRangeMin/Max.

    Measured on the priority-test copy of kyulan (2026-12-06), 2,786 records:
      1/2 on 1,907, no precision at all on 331, 1/3 on 205, 0/2 on 94, ... one record says 18/18.
    The CHECK keeps 0..9; dbo.ImportInstrumentPrecisionFromKyulan reports anything outside it
    rather than loading it.

    NULL = unknown. Readers fall back to today's behaviour (2 decimal places, no upper limit).

    Data: dbo.ImportInstrumentPrecisionFromKyulan (dry run by default).
*/
IF COL_LENGTH('dbo.MeasurementDevices', 'DefaultDecimalPlaces') IS NULL
    ALTER TABLE dbo.MeasurementDevices ADD DefaultDecimalPlaces TINYINT NULL;
GO
IF COL_LENGTH('dbo.MeasurementDevices', 'HighestDecimalPlaces') IS NULL
    ALTER TABLE dbo.MeasurementDevices ADD HighestDecimalPlaces TINYINT NULL;
GO
IF OBJECT_ID('dbo.CK_MeasurementDevices_DecimalPlaces', 'C') IS NULL
    ALTER TABLE dbo.MeasurementDevices ADD CONSTRAINT CK_MeasurementDevices_DecimalPlaces
        CHECK (    (DefaultDecimalPlaces IS NULL OR DefaultDecimalPlaces <= 9)
               AND (HighestDecimalPlaces IS NULL OR HighestDecimalPlaces <= 9)
               AND (DefaultDecimalPlaces IS NULL OR HighestDecimalPlaces IS NULL
                    OR DefaultDecimalPlaces <= HighestDecimalPlaces));
GO
/* MeasurementDeviceRanges arrives with MBA-1019, which is not on PROD yet (2026-12-06). Its own
   .table.sql creates these columns, so on a database without the table this part does nothing. */
IF OBJECT_ID('dbo.MeasurementDeviceRanges', 'U') IS NOT NULL
   AND COL_LENGTH('dbo.MeasurementDeviceRanges', 'DefaultDecimalPlaces') IS NULL
    ALTER TABLE dbo.MeasurementDeviceRanges ADD DefaultDecimalPlaces TINYINT NULL;
GO
IF OBJECT_ID('dbo.MeasurementDeviceRanges', 'U') IS NOT NULL
   AND COL_LENGTH('dbo.MeasurementDeviceRanges', 'HighestDecimalPlaces') IS NULL
    ALTER TABLE dbo.MeasurementDeviceRanges ADD HighestDecimalPlaces TINYINT NULL;
GO
IF OBJECT_ID('dbo.MeasurementDeviceRanges', 'U') IS NOT NULL
   AND OBJECT_ID('dbo.CK_MeasurementDeviceRanges_DecimalPlaces', 'C') IS NULL
    EXEC (N'ALTER TABLE dbo.MeasurementDeviceRanges ADD CONSTRAINT CK_MeasurementDeviceRanges_DecimalPlaces
        CHECK (    (DefaultDecimalPlaces IS NULL OR DefaultDecimalPlaces <= 9)
               AND (HighestDecimalPlaces IS NULL OR HighestDecimalPlaces <= 9)
               AND (DefaultDecimalPlaces IS NULL OR HighestDecimalPlaces IS NULL
                    OR DefaultDecimalPlaces <= HighestDecimalPlaces))');
GO
