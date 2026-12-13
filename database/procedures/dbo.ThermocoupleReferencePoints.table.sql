/*
    dbo.ThermocoupleReferencePoints                                                      MBA-1038
    ---------------------------------------------------------------------------------------------
    The ASTM E230 reference table of each thermocouple type: the thermoelectric voltage (mV) at every
    whole degree Celsius, reference junction at 0 °C. A reading in mV is converted to temperature by
    linear interpolation between the two points around it (MBA-1038).

    Loaded by database/data/Load-ThermocoupleReferencePoints.sql. E230's tables are the NIST ITS-90
    thermocouple tables (NIST Monograph 175), so the first load is NIST's own files
    (its90.nist.gov/ThermoDownloads), 1 °C steps, mV to 3 decimals. Each table is checked against
    Nofar's E230 Excel when it arrives (asked, Jira 38894).

    EmfMv is unique per type: the voltage rises strictly with temperature over every loaded table
    (checked by the load script), so a voltage names exactly one place in the table, and the index
    is what the lookup reads.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.ThermocoupleReferencePoints', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.ThermocoupleReferencePoints
    (
        ThermocoupleType CHAR(1)      NOT NULL,
        TemperatureC     SMALLINT     NOT NULL,
        EmfMv            DECIMAL(9,3) NOT NULL,

        CONSTRAINT PK_ThermocoupleReferencePoints PRIMARY KEY CLUSTERED (ThermocoupleType, TemperatureC),
        CONSTRAINT UQ_ThermocoupleReferencePoints_Emf UNIQUE (ThermocoupleType, EmfMv),
        CONSTRAINT FK_ThermocoupleReferencePoints_ThermocoupleTypes
            FOREIGN KEY (ThermocoupleType) REFERENCES dbo.ThermocoupleTypes (Code)
    );
END
GO
