/*
    dbo.DeviceCorrectionSets                                                             MBA-950
    ---------------------------------------------------------------------------------------------
    One row per certificate of one quantity of one device: "device 30-1121, %RH, version 7,
    interpolated over temperature". Its points are in dbo.DeviceCorrectionPoints.

    Replaces two tables, each of which could hold only one shape:
      dbo.MeasurementDevicesCorrections          one-axis RANGES with an equation text per range
      dbo.MeasurementDevicesHumidityCorrections  (temperature, humidity) POINTS, humidity only
    Both are now points in one table, and the set says how to read them (CorrectionMethodId).
    A range is two neighbouring points, so nothing is lost: on PROD's newest certificates the
    neighbouring range lines meet within 0.001 at all 5,259 joins but one (device 2298, a broken
    row), and no range leaves a gap (measured 2026-12-01/02).

    Columns
    -------
    MeasurementId           the quantity corrected (°C, %RH, ...), dbo.Measurements
    ConditionMeasurementId  the quantity of the second axis, for Interpolation2D only: °C for a
                            humidity certificate taken at several temperatures. NULL otherwise.
                            Each point carries its value in ConditionValue.
    CorrectionMethodId      dbo.CorrectionMethods
    CorVersion              numbered across the DEVICE, as MABA 2000 numbers them and as the old
                            table did: every new certificate of any quantity takes the device's
                            highest + 1. A quantity's current certificate is its set with the
                            highest CorVersion. Unlike the old table, a certificate of one quantity
                            never retires another quantity's (MBA-816 had to copy the other
                            quantities' rows forward for that reason).
    SourceSystem            'MABA2000'   copied from kyulan by the hourly sync
                            'Calibration' saved from a calibration report ("Save to DB", MBA-816)
                            'Manual'      typed in on the master points screen (MBA-950)
    SourceCorVersion        MABA 2000's own version number, for a MABA2000 set
    LegacyMeasurementDevicesId  the device record the certificate was entered on, when it is not
                            MeasurementDevicesId: a temperature/humidity logger was two records
                            (30-1000-1, 30-1000-2) until MBA-1019 made it one (30-1000).
    OrderDetailsItemId      the calibration a 'Calibration' set came from
    LegacyKey               where a migrated set came from: 'MDC:<device>/<quantity>/<version>' for
                            dbo.MeasurementDevicesCorrections, 'MDHC:<device>/<version>' for
                            dbo.MeasurementDevicesHumidityCorrections. Unique, so the migration
                            can be re-run and skips what it already copied.
    UnitID, MainCategoryId  carried from the old table; nothing reads them for the arithmetic

    Rows are never updated except IsDeleted. A deleted set is ignored by every reader.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.DeviceCorrectionSets', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.DeviceCorrectionSets
    (
        DeviceCorrectionSetId      INT IDENTITY(1,1) NOT NULL,
        MeasurementDevicesId       INT           NOT NULL,
        MeasurementId              INT           NOT NULL,
        ConditionMeasurementId     INT           NULL,
        CorrectionMethodId         TINYINT       NOT NULL,
        CorVersion                 INT           NOT NULL,
        SourceSystem               NVARCHAR(20)  NOT NULL,
        SourceCorVersion           INT           NULL,
        LegacyMeasurementDevicesId INT           NULL,
        OrderDetailsItemId         INT           NULL,
        LegacyKey                  NVARCHAR(60)  NULL,
        UnitID                    INT           NULL,
        MainCategoryId             INT           NULL,
        Note                       NVARCHAR(500) NULL,
        UpdateUserID               INT           NULL,
        CreatedDate                DATETIME2(3)  NOT NULL
            CONSTRAINT DF_DeviceCorrectionSets_CreatedDate DEFAULT (SYSUTCDATETIME()),
        IsDeleted                  BIT           NOT NULL
            CONSTRAINT DF_DeviceCorrectionSets_IsDeleted DEFAULT (0),

        CONSTRAINT PK_DeviceCorrectionSets PRIMARY KEY CLUSTERED (DeviceCorrectionSetId),
        CONSTRAINT FK_DeviceCorrectionSets_Device
            FOREIGN KEY (MeasurementDevicesId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_DeviceCorrectionSets_LegacyDevice
            FOREIGN KEY (LegacyMeasurementDevicesId) REFERENCES dbo.MeasurementDevices (ID),
        CONSTRAINT FK_DeviceCorrectionSets_Measurement
            FOREIGN KEY (MeasurementId) REFERENCES dbo.Measurements (ID),
        CONSTRAINT FK_DeviceCorrectionSets_ConditionMeasurement
            FOREIGN KEY (ConditionMeasurementId) REFERENCES dbo.Measurements (ID),
        CONSTRAINT FK_DeviceCorrectionSets_Method
            FOREIGN KEY (CorrectionMethodId) REFERENCES dbo.CorrectionMethods (CorrectionMethodId),
        CONSTRAINT FK_DeviceCorrectionSets_User
            FOREIGN KEY (UpdateUserID) REFERENCES dbo.Users (ID),
        CONSTRAINT CK_DeviceCorrectionSets_SourceSystem
            CHECK (SourceSystem IN (N'MABA2000', N'Calibration', N'Manual')),
        /* a second axis exactly when the method has one */
        CONSTRAINT CK_DeviceCorrectionSets_Condition
            CHECK ((CorrectionMethodId = 2 AND ConditionMeasurementId IS NOT NULL)
                OR (CorrectionMethodId = 1 AND ConditionMeasurementId IS NULL))
    );

    /* one live certificate per device, quantity and version */
    CREATE UNIQUE NONCLUSTERED INDEX UX_DeviceCorrectionSets_Version
        ON dbo.DeviceCorrectionSets (MeasurementDevicesId, MeasurementId, CorVersion)
        WHERE IsDeleted = 0;

    CREATE UNIQUE NONCLUSTERED INDEX UX_DeviceCorrectionSets_LegacyKey
        ON dbo.DeviceCorrectionSets (LegacyKey)
        WHERE LegacyKey IS NOT NULL;

    /* the hourly sync looks a MABA 2000 certificate up by its own version */
    CREATE NONCLUSTERED INDEX IX_DeviceCorrectionSets_Source
        ON dbo.DeviceCorrectionSets (SourceSystem, MeasurementDevicesId, MeasurementId, SourceCorVersion);
END
GO
/* CreatedDate is the server's LOCAL time, like dbo.MeasurementDevicesCorrections (GETDATE()) and
   MABA 2000's DateAdded, so migrated, synced and newly saved certificates share one clock
   (PR #82 review; the server runs at UTC+2). A table created with the first, UTC default gets the
   new default here; re-running is a no-op. */
IF EXISTS (SELECT 1 FROM sys.default_constraints
           WHERE name = N'DF_DeviceCorrectionSets_CreatedDate'
             AND parent_object_id = OBJECT_ID(N'dbo.DeviceCorrectionSets')
             AND definition LIKE N'%sysutcdatetime%')
BEGIN
    ALTER TABLE dbo.DeviceCorrectionSets DROP CONSTRAINT DF_DeviceCorrectionSets_CreatedDate;
    ALTER TABLE dbo.DeviceCorrectionSets ADD CONSTRAINT DF_DeviceCorrectionSets_CreatedDate
        DEFAULT (SYSUTCDATETIME()) FOR CreatedDate;
END
GO
