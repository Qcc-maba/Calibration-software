/*
    dbo.GetThermocoupleTypes                                                             MBA-1038
    ---------------------------------------------------------------------------------------------
    The thermocouple types page 1 of the calibration wizard offers, with the range each one is
    supported for (dbo.ThermocoupleTypes) and how far its E230 table reaches
    (dbo.ThermocoupleReferencePoints). A type with no table loaded is not offered: a reading could
    not be converted.
*/
CREATE OR ALTER PROCEDURE dbo.GetThermocoupleTypes
AS
BEGIN
    SET NOCOUNT ON;

    SELECT t.Code,
           t.AstmTable,
           t.SupportedMinC,
           t.SupportedMaxC,
           TableMinC = p.MinC,
           TableMaxC = p.MaxC
    FROM dbo.ThermocoupleTypes AS t
    JOIN (SELECT ThermocoupleType, MinC = MIN(TemperatureC), MaxC = MAX(TemperatureC)
          FROM dbo.ThermocoupleReferencePoints
          GROUP BY ThermocoupleType) AS p ON p.ThermocoupleType = t.Code
    WHERE t.IsActive = 1
    ORDER BY t.Code;
END;
GO
