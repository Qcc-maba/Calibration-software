/*
    SensorToLoggerRelation - DecimalPlaces                                              MBA-843
    ---------------------------------------------------------------------------------------------
    The resolution a calibrator chose for a master sensor in the logger dialog: how many decimal
    places its readings are SHOWN with (the live table, the graph, the Excel export). Readings are
    saved as the logger sent them; only their display is rounded (Ezequiel, 2026-12-06).

    It belongs to the sensor-on-this-logger setup, not to the sensor: the same sensor may be read
    with a different resolution on another logger, and the graph rebuilds the setup from these rows
    after a reload.

    NULL = never chosen: the sensor's own default applies (MeasurementDevices.DefaultDecimalPlaces,
    else 2). The limit, MeasurementDevices.HighestDecimalPlaces, is not a constraint here, since it
    can change after the choice was saved: dbo.AssignMeasurmentDevicesToCalibrator refuses a new
    value above it, and dbo.GetSensorsConfiguredByCalibrator caps a saved one at it on read.
*/
IF COL_LENGTH('dbo.SensorToLoggerRelation', 'DecimalPlaces') IS NULL
    ALTER TABLE dbo.SensorToLoggerRelation ADD DecimalPlaces TINYINT NULL;
GO
IF OBJECT_ID('dbo.CK_SensorToLoggerRelation_DecimalPlaces', 'C') IS NULL
    ALTER TABLE dbo.SensorToLoggerRelation ADD CONSTRAINT CK_SensorToLoggerRelation_DecimalPlaces
        CHECK (DecimalPlaces IS NULL OR DecimalPlaces <= 9);
GO
