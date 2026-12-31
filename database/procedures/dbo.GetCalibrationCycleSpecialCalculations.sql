/*
    dbo.GetCalibrationCycleSpecialCalculations                                             MBA-502
    ---------------------------------------------------------------------------------------------
    The saved Special Calculations (F0, humidity distribution) on the live cycles of one order line:
    one row per channel of each live calculation, in cycle order, then type, then channel. Written
    by dbo.SaveCalibrationCycleSpecialCalculations; see dbo.CalibrationCycleSpecialCalculations for
    what is stored.

    The app reads it when a device's cycles load, so a reload or re-opening the order shows the
    results again, and a later save does not start from an empty list.

    The times come back as text in UTC, ISO 8601 with a Z, as dbo.GetCalibrationCycleMarkers returns
    them (MBA-1020): CalibrationCycleStartDate (to match each row to its cycle exactly), RangeStart,
    RangeEnd and SavedAt (when the calculation was saved).

    The calculation's own columns repeat on each of its channel rows. Channel columns of the other
    type are NULL: F0Minutes, NotCalculated and GapSeconds on F0; HumidityAverage, HumidityMin and
    HumidityMax on HumidityDistribution. An F0 channel with NotCalculated has no F0Minutes (39496).

    A calculation of a deleted cycle is not returned. A line with none returns no rows.
*/
CREATE OR ALTER PROCEDURE dbo.GetCalibrationCycleSpecialCalculations
    @OrderDetailsItemId INT
AS
BEGIN
    SET NOCOUNT ON;

    SELECT s.CalibrationCycleSpecialCalculationId,
           s.OrderDetailsItemId,
           CalibrationCycleStartDate = CONVERT(VARCHAR(23), s.CalibrationCycleStartDate, 126) + 'Z',
           s.CalculationType,
           RangeStart = CONVERT(VARCHAR(23), s.RangeStart, 126) + 'Z',
           RangeEnd   = CONVERT(VARCHAR(23), s.RangeEnd, 126) + 'Z',
           s.ReferenceTemperature,
           s.ZValue,
           s.ReferenceTemperatureChannel,
           s.ReferenceHumidityChannel,
           SavedAt = CONVERT(VARCHAR(23), s.CreatedDate, 126) + 'Z',
           Channel = c.ChannelNumber,
           c.F0Minutes,
           c.NotCalculated,
           c.GapSeconds,
           c.HumidityAverage,
           c.HumidityMin,
           c.HumidityMax
    FROM dbo.CalibrationCycleSpecialCalculations AS s
    JOIN dbo.CalibrationCycles AS cy
      ON cy.OrderDetailsItemId = s.OrderDetailsItemId
     AND cy.CalibrationCycleStartDate = s.CalibrationCycleStartDate
    JOIN dbo.CalibrationCycleSpecialCalculationChannels AS c
      ON c.CalibrationCycleSpecialCalculationId = s.CalibrationCycleSpecialCalculationId
    WHERE s.OrderDetailsItemId = @OrderDetailsItemId
      AND s.IsDeleted = 0
      AND cy.IsDeleted = 0
    ORDER BY s.CalibrationCycleStartDate, s.CalculationType, c.ChannelNumber;
END;
GO
