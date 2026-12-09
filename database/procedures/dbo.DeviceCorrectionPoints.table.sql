/*
    dbo.DeviceCorrectionPoints                                                           MBA-950
    ---------------------------------------------------------------------------------------------
    The points of a certificate (dbo.DeviceCorrectionSets): at a reference value, what the device
    showed.

    Columns
    -------
    Reference       the reference standard's value, in the set's quantity
    Reading         what the device showed there
    Deviation       Reading - Reference. COMPUTED, so it can never disagree with the two values
                    it comes from. The old humidity table stored all three and needed a CHECK to
                    keep them consistent; the old range table stored only the deviation, so what
                    the device actually read was lost. Compensation subtracts it:
                    corrected = reading - deviation.
    ConditionValue  the second axis, for an Interpolation2D set (e.g. the chamber temperature of
                    a humidity point). NULL for Interpolation1D.
    SourceRowId     for a point copied from MABA 2000: the MeasurementDevicesCorrectionsSourceId
                    of the range it starts. The hourly sync uses it to skip ranges it has already
                    copied. The last point of a certificate ends a range and has none.

    Points migrated from the range table were stored as (Value1, deviation at Value1) only, so
    their Reading is reconstructed as Reference + Deviation. The arithmetic needs only the
    deviation, so the reconstruction changes no result.

    Precision: DECIMAL(18,6), against the old table's DECIMAL(25,15). Measured on PROD 2026-12-02
    over the 31,791 live range rows: no Value1 or Value2 has a digit past the 6th decimal, so no two
    references collapse. 602 stored deviations do, all of them °C (the smallest 3.4e-7 °C, 21-266),
    so rounding moves a deviation by at most 5e-7 °C, far below any temperature resolution. Widen
    the columns (and the casts in the migration, the sync and the save procedures) only if a
    small-magnitude quantity (mV, µA) is ever certified here.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.DeviceCorrectionPoints', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.DeviceCorrectionPoints
    (
        DeviceCorrectionPointId INT IDENTITY(1,1) NOT NULL,
        DeviceCorrectionSetId   INT           NOT NULL,
        ConditionValue          DECIMAL(18,6) NULL,
        Reference               DECIMAL(18,6) NOT NULL,
        Reading                 DECIMAL(18,6) NOT NULL,
        Deviation               AS (Reading - Reference) PERSISTED,
        SourceRowId             INT           NULL,

        CONSTRAINT PK_DeviceCorrectionPoints PRIMARY KEY CLUSTERED (DeviceCorrectionPointId),
        CONSTRAINT FK_DeviceCorrectionPoints_Set
            FOREIGN KEY (DeviceCorrectionSetId) REFERENCES dbo.DeviceCorrectionSets (DeviceCorrectionSetId)
    );

    /* one point per (condition, reference) in a set: two would make a segment or a triangle of
       no width. ConditionValue is NULL for every point of a one-axis set, and a unique index
       treats NULLs as equal, so this also keeps Reference unique there. */
    CREATE UNIQUE NONCLUSTERED INDEX UX_DeviceCorrectionPoints_Point
        ON dbo.DeviceCorrectionPoints (DeviceCorrectionSetId, ConditionValue, Reference)
        INCLUDE (Reading);

    CREATE NONCLUSTERED INDEX IX_DeviceCorrectionPoints_SourceRow
        ON dbo.DeviceCorrectionPoints (SourceRowId)
        WHERE SourceRowId IS NOT NULL;
END
GO
