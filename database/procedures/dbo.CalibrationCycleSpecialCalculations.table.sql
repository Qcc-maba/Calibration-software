/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index below needs them, and so does every procedure that writes the
   table, which keeps the settings it was created with. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.CalibrationCycleSpecialCalculations                                                MBA-502
    ---------------------------------------------------------------------------------------------
    The Special Calculations a calibrator ran on one chamber cycle's Summary screen: F0 and the
    humidity distribution worked out from temperature. One row per calculation; its per-channel
    results are in dbo.CalibrationCycleSpecialCalculationChannels.

    Why a table: Nofar chose to save the results with the cycle in tables of their own (Jira 39422,
    option 1) rather than as a cycle remark. Before this, nothing stored them: no table, column or
    procedure on STAGE held F0, a z value or a humidity distribution (checked 2026-12-31). The report
    will show F0 as an extra column of the regular results table (39496, a separate ticket).

    What a calculation belongs to
    -----------------------------
    One cycle, by the key of dbo.CalibrationCycles: (OrderDetailsItemId, CalibrationCycleStartDate).
    Changing a cycle's start time moves the cycle, so dbo.MoveCalibrationCycleSpecialCalculations
    carries the calculations along inside dbo.UpdateCalibrationCycle, and dbo.DeleteCalibrationCycle
    retires them with the cycle.

    At most one live calculation of each type per cycle (the filtered unique index): calculating
    again replaces the result, as it does on the screen.

    The two types
    -------------
        F0                    ReferenceTemperature (Tref, default 121.1 C) and ZValue (default 10 C)
                              as the calibrator set them (39422). Per channel: F0 in minutes, or why
                              it was not calculated (39496).
        HumidityDistribution  ReferenceTemperatureChannel and ReferenceHumidityChannel: the logger
                              channels the vapour content is taken from, the same throughout the
                              chamber (39319). Per channel: the humidity's average, min and max.
    RangeStart / RangeEnd are the marker range the calculation ran on, in UTC like the cycle's start
    (MBA-1020), to the millisecond as the markers are. Duration and reading count are not stored
    (39496): the range gives the duration.

    A save never updates a row: it soft-deletes the calculation it replaces and inserts the new one.
    Only dbo.MoveCalibrationCycleSpecialCalculations changes a live row, and only its
    CalibrationCycleStartDate.
*/
IF OBJECT_ID('dbo.CalibrationCycleSpecialCalculations', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationCycleSpecialCalculations
    (
        CalibrationCycleSpecialCalculationId INT IDENTITY(1,1) NOT NULL,
        OrderDetailsItemId                   INT               NOT NULL,
        CalibrationCycleStartDate            DATETIME2(0)      NOT NULL,
        CalculationType                      NVARCHAR(30)      NOT NULL,
        RangeStart                           DATETIME2(3)      NOT NULL,
        RangeEnd                             DATETIME2(3)      NOT NULL,
        ReferenceTemperature                 DECIMAL(18,6)     NULL,
        ZValue                               DECIMAL(18,6)     NULL,
        ReferenceTemperatureChannel          INT               NULL,
        ReferenceHumidityChannel             INT               NULL,
        IsDeleted                            BIT               NOT NULL
            CONSTRAINT DF_CalibrationCycleSpecialCalculations_IsDeleted DEFAULT (0),
        CreatedDate                          DATETIME2(0)      NOT NULL
            CONSTRAINT DF_CalibrationCycleSpecialCalculations_CreatedDate DEFAULT (SYSUTCDATETIME()),
        CreatedByUserId                      INT               NULL,
        UpdatedDate                          DATETIME2(0)      NULL,
        UpdateUserID                         INT               NULL,

        CONSTRAINT PK_CalibrationCycleSpecialCalculations PRIMARY KEY CLUSTERED (CalibrationCycleSpecialCalculationId),
        CONSTRAINT FK_CalibrationCycleSpecialCalculations_CalibrationCycles
            FOREIGN KEY (OrderDetailsItemId, CalibrationCycleStartDate)
            REFERENCES dbo.CalibrationCycles (OrderDetailsItemId, CalibrationCycleStartDate),
        CONSTRAINT CK_CalibrationCycleSpecialCalculations_Type CHECK
            (CalculationType IN (N'F0', N'HumidityDistribution')),
        CONSTRAINT CK_CalibrationCycleSpecialCalculations_Range CHECK (RangeStart < RangeEnd),
        /* each type carries its own parameters and none of the other's */
        CONSTRAINT CK_CalibrationCycleSpecialCalculations_Parameters CHECK
            (   (    CalculationType = N'F0'
                 AND ReferenceTemperature IS NOT NULL AND ZValue IS NOT NULL AND ZValue > 0
                 AND ReferenceTemperatureChannel IS NULL AND ReferenceHumidityChannel IS NULL)
             OR (    CalculationType = N'HumidityDistribution'
                 AND ReferenceTemperature IS NULL AND ZValue IS NULL
                 AND ReferenceTemperatureChannel > 0 AND ReferenceHumidityChannel > 0
                 AND ReferenceTemperatureChannel <> ReferenceHumidityChannel))
    );
END
GO

/* one live calculation of each type per cycle */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'UX_CalibrationCycleSpecialCalculations_CycleType'
                                         AND object_id = OBJECT_ID('dbo.CalibrationCycleSpecialCalculations'))
CREATE UNIQUE NONCLUSTERED INDEX UX_CalibrationCycleSpecialCalculations_CycleType
    ON dbo.CalibrationCycleSpecialCalculations (OrderDetailsItemId, CalibrationCycleStartDate, CalculationType)
    WHERE IsDeleted = 0;
GO
