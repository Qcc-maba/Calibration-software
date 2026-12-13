/*
    dbo.GetThermocoupleReferencePoints                                                   MBA-1038
    ---------------------------------------------------------------------------------------------
    One thermocouple type's ASTM E230 table: the voltage (mV) at every whole degree Celsius,
    ordered by voltage. The sensors table converts a reading in mV with it, by linear interpolation
    between the two points around the reading, and needs the whole table once per type (at most
    1,819 rows, type S and R).

    An unknown or inactive type returns no rows.
*/
CREATE OR ALTER PROCEDURE dbo.GetThermocoupleReferencePoints
    @ThermocoupleType CHAR(1)
AS
BEGIN
    SET NOCOUNT ON;

    SELECT p.TemperatureC, p.EmfMv
    FROM dbo.ThermocoupleReferencePoints AS p
    JOIN dbo.ThermocoupleTypes AS t ON t.Code = p.ThermocoupleType AND t.IsActive = 1
    WHERE p.ThermocoupleType = @ThermocoupleType
    ORDER BY p.EmfMv;
END;
GO
