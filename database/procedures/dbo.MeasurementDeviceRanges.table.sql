/*
    dbo.MeasurementDeviceRanges                                                         MBA-1019
    ---------------------------------------------------------------------------------------------
    One row per measurement range of a device that measures more than one quantity: "30-1000,
    Temperature, -30..60 °C" and "30-1000, Humidity, 10..90 %RH". Until MBA-1019 such a device was
    two or more records (30-1000-1 for °C, 30-1000-2 for %RH), each with its own range, dates and
    certificate. The certificates already live per quantity in dbo.DeviceCorrectionSets (MBA-950);
    this table holds the rest of what each record carried.

    A device with NO rows here has one range, on dbo.MeasurementDevices as before
    (WorkRangeMin/Max/UnitId). Only the merged devices get rows, so the thousands of single-range
    devices are untouched. dbo.fnMeasurementDeviceRanges reads both shapes as one.

    The device record is DERIVED from these rows, written in the same transaction by whoever writes
    them (the migration, the calibration save):
      MeasurementDevices.CalibrationDate  = the latest range CalibrationDate      (Nofar, 38566)
      MeasurementDevices.NextCalibration  = the furthest range NextCalibration    (Nofar, 38566)
      WorkRangeMin/Max/UnitId             = the Temperature range, else the only range
      WorkRangeMin2/Max2/UnitId2          = the Humidity range when there is also a Temperature one
    The two slots are MBA-902's (dbo.MeasurementDevices.SecondWorkRange.sql, slot 1 = temperature),
    which the app (workRanges) and the station (MasterWorkRange) already read, so they keep working.

    Columns
    -------
    MeasurementId        the quantity of the range (dbo.Measurements: °C, %RH). Its name is the
                         range's name. One live range per device and quantity.
    RangeMin/RangeMax    the range, in UnitId
    UnitId               dbo.MeasurementDeviceUnits. Follows the quantity: on the old -2 records
                         WorkRangeUnitId said °C on 397 of the 410 30-…-2 records (PROD 2026-12-02).
    Resolution           NUMERIC: the device table's Resolution is INT and cannot hold 0.1
    AllowMin/MaxOutOfRange  as on dbo.MeasurementDevices
    CalibrationDate      NULL = the range is "Not calibrated" (ticket criterion 4). There is no
    NextCalibration        separate status flag that could disagree with the dates.
    LegacyMabaID         the record this range came from ('30-1000-2'). The hourly MABA 2000 sync
                         and kyulan still use that number: dbo.fnDeviceForMabaId resolves it to this
                         device and quantity. Unique, so one old number maps to one range.
    LegacyMeasurementDevicesId  that record's ID. It is the device's own ID when the record was
                         renamed to the base number instead of retired.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.MeasurementDeviceRanges', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.MeasurementDeviceRanges
    (
        MeasurementDeviceRangeId   INT IDENTITY(1,1) NOT NULL,
        MeasurementDevicesId       INT            NOT NULL,
        MeasurementId              INT            NOT NULL,
        RangeMin                   NUMERIC(18, 6) NULL,
        RangeMax                   NUMERIC(18, 6) NULL,
        UnitId                     INT            NULL,
        Resolution                 NUMERIC(18, 6) NULL,
        /* MBA-843: decimal places, from kyulan DefaultPrecision / HighestPrecision
           (database/schema/dbo.MeasurementDevices.DecimalPlaces.sql adds them to existing tables) */
        DefaultDecimalPlaces       TINYINT        NULL,
        HighestDecimalPlaces       TINYINT        NULL,
        AllowMinOutOfRange         BIT            NULL,
        AllowMaxOutOfRange         BIT            NULL,
        CalibrationDate            DATE           NULL,   /* MBA-1020: a calendar day (was DATETIME2) */
        NextCalibration            DATE           NULL,
        LegacyMabaID               NVARCHAR(50)   NULL,
        LegacyMeasurementDevicesId INT            NULL,
        CreateDate                 DATETIME2(3)   NOT NULL
            CONSTRAINT DF_MeasurementDeviceRanges_CreateDate DEFAULT (SYSUTCDATETIME()),
        UpdateDate                 DATETIME2(3)   NULL,
        UpdateUserID               INT            NULL,
        IsDeleted                  BIT            NOT NULL
            CONSTRAINT DF_MeasurementDeviceRanges_IsDeleted DEFAULT (0),

        CONSTRAINT PK_MeasurementDeviceRanges PRIMARY KEY CLUSTERED (MeasurementDeviceRangeId),
        CONSTRAINT FK_MeasurementDeviceRanges_Device
            FOREIGN KEY (MeasurementDevicesId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_MeasurementDeviceRanges_LegacyDevice
            FOREIGN KEY (LegacyMeasurementDevicesId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_MeasurementDeviceRanges_Measurement
            FOREIGN KEY (MeasurementId) REFERENCES dbo.Measurements (ID),
        CONSTRAINT FK_MeasurementDeviceRanges_Unit
            FOREIGN KEY (UnitId) REFERENCES dbo.MeasurementDeviceUnits (MeasurementDeviceUnitId),
        CONSTRAINT FK_MeasurementDeviceRanges_User
            FOREIGN KEY (UpdateUserID) REFERENCES dbo.Users (ID),
        CONSTRAINT CK_MeasurementDeviceRanges_Range
            CHECK (RangeMin IS NULL OR RangeMax IS NULL OR RangeMin <= RangeMax),
        CONSTRAINT CK_MeasurementDeviceRanges_DecimalPlaces
            CHECK (    (DefaultDecimalPlaces IS NULL OR DefaultDecimalPlaces <= 9)
                   AND (HighestDecimalPlaces IS NULL OR HighestDecimalPlaces <= 9)
                   AND (DefaultDecimalPlaces IS NULL OR HighestDecimalPlaces IS NULL
                        OR DefaultDecimalPlaces <= HighestDecimalPlaces))
    );

    /* one live range per device and quantity */
    CREATE UNIQUE NONCLUSTERED INDEX UX_MeasurementDeviceRanges_Quantity
        ON dbo.MeasurementDeviceRanges (MeasurementDevicesId, MeasurementId)
        WHERE IsDeleted = 0;

    /* one old number maps to one range; dbo.fnDeviceForMabaId looks it up */
    CREATE UNIQUE NONCLUSTERED INDEX UX_MeasurementDeviceRanges_LegacyMabaID
        ON dbo.MeasurementDeviceRanges (LegacyMabaID)
        INCLUDE (MeasurementDevicesId, MeasurementId)
        WHERE LegacyMabaID IS NOT NULL AND IsDeleted = 0;
END
GO
