-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.SaveCalibrationFilterValueV2                                                      MBA-1039
    ---------------------------------------------------------------------------------------------
    A temperature range of the sensors table (TemperatureRangeDialog, masterDevices.
    saveCalibrationFilterValueV2): one row in dbo.MeasurmentPointsToOrderDetailsItems named after
    the value ("200"), at (0,0), channel 0, on the lowest sensor id. The sensors-table header reads
    these rows back as its range chips.

    The procedure existed on both servers without a file in git; this file starts from their
    definition of 2026-12-20 (identical on the STAGE copy and PROD), unchanged except that a row it
    inserts is stamped PointSource = 3, so the chamber screens and the chamber save leave it alone
    (database/schema/dbo.MeasurmentPointsToOrderDetailsItems.PointSource.sql), and that its lookups
    look at range rows only (review of PR #146): matched on NominalValue or name across every row of
    the item, a sensors-table reading with nominal 200 stopped range 200 from being created, and the
    restore branch un-deleted a soft-deleted reading or chamber point of that value. A range row is
    PointSource 3, or, not classified yet, one of this procedure's shape (channel 0 at (0,0)).
*/
CREATE OR ALTER PROCEDURE [dbo].[SaveCalibrationFilterValueV2]
    @LoggedInUserEmail  NVARCHAR(255),
    @OrderDetailsItemId INT,
    @MasterValue        DECIMAL(18, 4),
    @MasterValueUnitId  INT = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @UserId INT = (
        SELECT TOP 1 ID FROM dbo.Users WHERE Email = @LoggedInUserEmail
    );

    DECLARE @DefaultSensorId INT = (
        SELECT TOP 1 ID FROM dbo.MeasurementDevices ORDER BY ID ASC
    );

    -- Format nicely: e.g. 200 instead of 200.0000
    DECLARE @PointName NVARCHAR(50) = CAST(CAST(@MasterValue AS FLOAT) AS NVARCHAR(50));

    -- Safe MasterValue for decimal(10,8) column
    DECLARE @SafeMasterValue DECIMAL(10, 8) = NULL;
    IF @MasterValue > -100 AND @MasterValue < 100
        SET @SafeMasterValue = CAST(@MasterValue AS DECIMAL(10, 8));

    -- If the filter point already exists and is active, do nothing
    IF EXISTS (
        SELECT 1
        FROM dbo.MeasurmentPointsToOrderDetailsItems
        WHERE OrderDetailsItemId = @OrderDetailsItemId
          AND (NominalValue = @MasterValue OR MeasurmentPointName = @PointName)
          AND (PointSource = 3 OR (PointSource IS NULL AND ChannelNumber = 0
               AND MeasurmentPointCoordX = 0 AND MeasurmentPointCoordY = 0))   -- MBA-1039: range rows only
          AND IsDeleted = 0
    )
    BEGIN
        RETURN;
    END

    -- If it was soft-deleted, restore it
    IF EXISTS (
        SELECT 1
        FROM dbo.MeasurmentPointsToOrderDetailsItems
        WHERE OrderDetailsItemId = @OrderDetailsItemId
          AND (NominalValue = @MasterValue OR MeasurmentPointName = @PointName)
          AND (PointSource = 3 OR (PointSource IS NULL AND ChannelNumber = 0
               AND MeasurmentPointCoordX = 0 AND MeasurmentPointCoordY = 0))   -- MBA-1039: range rows only
          AND IsDeleted = 1
    )
    BEGIN
        UPDATE dbo.MeasurmentPointsToOrderDetailsItems
        SET IsDeleted = 0,
            MasterValueUnitId = @MasterValueUnitId,
            MasterValue = @SafeMasterValue,
            NominalValue = @MasterValue,
            UpdatedDate = SYSUTCDATETIME(),
            UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId
          AND (NominalValue = @MasterValue OR MeasurmentPointName = @PointName)
          AND (PointSource = 3 OR (PointSource IS NULL AND ChannelNumber = 0
               AND MeasurmentPointCoordX = 0 AND MeasurmentPointCoordY = 0))   -- MBA-1039: range rows only
          AND IsDeleted = 1;
        RETURN;
    END

    -- Insert new calibration filter point
    INSERT INTO dbo.MeasurmentPointsToOrderDetailsItems (
        OrderDetailsItemId,
        SensorMeasurementDeviceId,
        MeasurmentPointName,
        MeasurmentPointCoordX,
        MeasurmentPointCoordY,
        ChannelNumber,
        MasterValue,
        NominalValue,
        MasterValueUnitId,
        UpdateUserID,
        IsDeleted,
        PointSource         -- MBA-1039: 3 = a temperature range of the sensors table
    )
    VALUES (
        @OrderDetailsItemId,
        @DefaultSensorId,   -- valid sensor FK
        @PointName,         -- e.g. "200"
        0,                  -- CoordX
        0,                  -- CoordY
        0,                  -- ChannelNumber = 0
        @SafeMasterValue,   -- MasterValue
        @MasterValue,       -- NominalValue
        @MasterValueUnitId,
        @UserId,
        0,
        3
    );
END
GO
