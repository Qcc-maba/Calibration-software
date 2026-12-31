/*
    dbo.CalibrationCycleSpecialCalculationChannels                                         MBA-502
    ---------------------------------------------------------------------------------------------
    The per-channel results of one row of dbo.CalibrationCycleSpecialCalculations. Deploy that
    table first (the foreign key).

    ChannelNumber is the logger channel (the n of the app's graph key Ch_n), so the report can put
    F0 beside the channel's other results (39496).

    F0 rows: F0Minutes, or NotCalculated when the channel could not be calculated - Nofar, 39496:
    the channel stays in the results, "Not calculated: gap of X seconds".
        GapTooLong      a gap between readings longer than 60 seconds (39319); GapSeconds says how long
        TooFewReadings  not enough readings in the range
    HumidityDistribution rows: HumidityAverage, HumidityMin, HumidityMax (%RH).
    Which columns a row of each type may fill needs the parent's type, so
    dbo.SaveCalibrationCycleSpecialCalculations checks that; the checks below hold for any row.

    The rows have no soft delete of their own: they live and die with their parent row, which a save
    soft-deletes whole and replaces with a new one. F0Minutes is DECIMAL(38,6), up to 1e32: F0
    grows tenfold every z degrees above Tref, so a hot dry-heat chamber calculated with the steam
    defaults (121.1 / 10) reaches 1e23 near 350 C (review of #188). Real runs are far below that;
    a value beyond it is refused as out of range.
*/
IF OBJECT_ID('dbo.CalibrationCycleSpecialCalculationChannels', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationCycleSpecialCalculationChannels
    (
        CalibrationCycleSpecialCalculationChannelId INT IDENTITY(1,1) NOT NULL,
        CalibrationCycleSpecialCalculationId        INT               NOT NULL,
        ChannelNumber                               INT               NOT NULL,
        F0Minutes                                   DECIMAL(38,6)     NULL,
        NotCalculated                               NVARCHAR(20)      NULL,
        GapSeconds                                  DECIMAL(18,3)     NULL,
        HumidityAverage                             DECIMAL(18,6)     NULL,
        HumidityMin                                 DECIMAL(18,6)     NULL,
        HumidityMax                                 DECIMAL(18,6)     NULL,

        CONSTRAINT PK_CalibrationCycleSpecialCalculationChannels PRIMARY KEY CLUSTERED (CalibrationCycleSpecialCalculationChannelId),
        CONSTRAINT FK_CalibrationCycleSpecialCalculationChannels_Calculation
            FOREIGN KEY (CalibrationCycleSpecialCalculationId)
            REFERENCES dbo.CalibrationCycleSpecialCalculations (CalibrationCycleSpecialCalculationId),
        CONSTRAINT UQ_CalibrationCycleSpecialCalculationChannels_Channel
            UNIQUE (CalibrationCycleSpecialCalculationId, ChannelNumber),
        CONSTRAINT CK_CalibrationCycleSpecialCalculationChannels_Channel CHECK (ChannelNumber > 0),
        CONSTRAINT CK_CalibrationCycleSpecialCalculationChannels_NotCalculated CHECK
            (   NotCalculated IS NULL
             OR (NotCalculated IN (N'GapTooLong', N'TooFewReadings') AND F0Minutes IS NULL)),
        /* the gap is there exactly when the reason is a gap */
        CONSTRAINT CK_CalibrationCycleSpecialCalculationChannels_Gap CHECK
            (   (NotCalculated = N'GapTooLong' AND GapSeconds > 0)
             OR (ISNULL(NotCalculated, N'') <> N'GapTooLong' AND GapSeconds IS NULL)),
        CONSTRAINT CK_CalibrationCycleSpecialCalculationChannels_F0 CHECK (F0Minutes IS NULL OR F0Minutes >= 0),
        CONSTRAINT CK_CalibrationCycleSpecialCalculationChannels_MinMax CHECK
            (HumidityMin IS NULL OR HumidityMax IS NULL OR HumidityMin <= HumidityMax)
    );
END
GO
