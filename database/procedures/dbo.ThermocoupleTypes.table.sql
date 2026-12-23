/*
    dbo.ThermocoupleTypes                                                                MBA-1038
    ---------------------------------------------------------------------------------------------
    The thermocouple types a customer's thermocouple can be calibrated as, when the lab reads it in
    mV and converts the reading to temperature per ASTM E230 (cold junction in a 0 °C bath). One row
    per type; its table of points is dbo.ThermocoupleReferencePoints.

    Code is the type's letter and is the key everywhere (OrderDetailsItems.ThermocoupleType points
    at it), so STAGE and PROD cannot disagree about which type an id means.

    SupportedMinC / SupportedMaxC are the range the calibration is supported for. A reading that
    converts to a temperature outside it gets a warning and no value. Nofar (Jira 39262): warn
    outside the range of each type's E230 table, negative part included (J, R and S too). Her E230
    Excel (MBA-1038 attachment) is the reference for the ranges: the full NIST table, except J,
    which it stops at 760 °C (NIST goes to 1200; asked her whether 1200 is wanted). Moving a range
    is a change of these two numbers, not a reload of the points.

    AstmTable is the E230 table the type's points come from, shown to the calibrator.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.ThermocoupleTypes', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.ThermocoupleTypes
    (
        Code          CHAR(1)       NOT NULL,
        AstmTable     NVARCHAR(20)  NOT NULL,
        SupportedMinC DECIMAL(9,3)  NOT NULL,
        SupportedMaxC DECIMAL(9,3)  NOT NULL,
        IsActive      BIT           NOT NULL CONSTRAINT DF_ThermocoupleTypes_IsActive DEFAULT (1),

        CONSTRAINT PK_ThermocoupleTypes PRIMARY KEY CLUSTERED (Code),
        /* binary: the database collation is case-insensitive, so '[A-Z]' alone accepts 'k' (review of #124) */
        CONSTRAINT CK_ThermocoupleTypes_Code CHECK (Code COLLATE Latin1_General_100_BIN2 LIKE '[A-Z]'),
        CONSTRAINT CK_ThermocoupleTypes_Range CHECK (SupportedMinC < SupportedMaxC)
    );
END
GO
/* The ranges are the E230 tables' (Nofar, Jira 39262); J stops at 760 °C as in her Excel. */
MERGE dbo.ThermocoupleTypes AS t
USING (VALUES
    ('T', N'Table 22', CAST(-270 AS DECIMAL(9,3)), CAST( 400 AS DECIMAL(9,3))),
    ('S', N'Table 20', CAST( -50 AS DECIMAL(9,3)), CAST(1768 AS DECIMAL(9,3))),
    ('R', N'Table 18', CAST( -50 AS DECIMAL(9,3)), CAST(1768 AS DECIMAL(9,3))),
    ('K', N'Table 14', CAST(-270 AS DECIMAL(9,3)), CAST(1372 AS DECIMAL(9,3))),
    ('J', N'Table 12', CAST(-210 AS DECIMAL(9,3)), CAST( 760 AS DECIMAL(9,3))),
    ('E', N'Table 10', CAST(-270 AS DECIMAL(9,3)), CAST(1000 AS DECIMAL(9,3)))
) AS s (Code, AstmTable, SupportedMinC, SupportedMaxC)
ON t.Code = s.Code
WHEN MATCHED AND (t.AstmTable <> s.AstmTable OR t.SupportedMinC <> s.SupportedMinC
                  OR t.SupportedMaxC <> s.SupportedMaxC)
    THEN UPDATE SET AstmTable = s.AstmTable, SupportedMinC = s.SupportedMinC, SupportedMaxC = s.SupportedMaxC
WHEN NOT MATCHED BY TARGET
    THEN INSERT (Code, AstmTable, SupportedMinC, SupportedMaxC) VALUES (s.Code, s.AstmTable, s.SupportedMinC, s.SupportedMaxC);
GO
