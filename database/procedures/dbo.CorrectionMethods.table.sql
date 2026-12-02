/*
    dbo.CorrectionMethods                                                                MBA-950
    ---------------------------------------------------------------------------------------------
    How a device's certificate turns a reading into a deviation. One row per method; every
    certificate (dbo.DeviceCorrectionSets) names one.

    Why the method is stored, and not derived from the device or the quantity
    -------------------------------------------------------------------------
    The same device can hold certificates of different shapes: a temperature/humidity logger has a
    one-axis °C certificate and a two-axis %RH certificate. A humidity master can hold an old
    one-axis curve (entered in MABA 2000) or new points over temperature and humidity. MBA-831's
    ITS-90 coefficients are a third shape. Nothing about the device says which one applies.

    Methods
    -------
    1 Interpolation1D   piecewise-linear over the quantity's own reference value; beyond the first
                        or last point the end segment's line is continued. The same arithmetic as
                        dbo.fnMasterValueAfterCorrection over its ranges, and as the station's
                        CalibrationRepository over (Value1, Deviation).
    2 Interpolation2D   over (condition, reference), e.g. (temperature, %RH): the triangle of
                        points around the reading, a line when the points are collinear, a single
                        point as a constant (Nofar, MBA-950, 38472).

    The ids are fixed and written here, not generated: the functions branch on them.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
IF OBJECT_ID('dbo.CorrectionMethods', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CorrectionMethods
    (
        CorrectionMethodId TINYINT       NOT NULL,
        Code               NVARCHAR(30)  NOT NULL,
        Description        NVARCHAR(400) NOT NULL,

        CONSTRAINT PK_CorrectionMethods PRIMARY KEY CLUSTERED (CorrectionMethodId),
        CONSTRAINT UQ_CorrectionMethods_Code UNIQUE (Code)
    );
END
GO
MERGE dbo.CorrectionMethods AS t
USING (VALUES
    (CAST(1 AS TINYINT), N'Interpolation1D',
     N'Piecewise-linear over the reference value; the end segment is continued beyond the points.'),
    (CAST(2 AS TINYINT), N'Interpolation2D',
     N'Triangle interpolation over (condition, reference), e.g. (temperature, humidity).')
) AS s (CorrectionMethodId, Code, Description)
ON t.CorrectionMethodId = s.CorrectionMethodId
WHEN MATCHED AND (t.Code <> s.Code OR t.Description <> s.Description)
    THEN UPDATE SET Code = s.Code, Description = s.Description
WHEN NOT MATCHED BY TARGET
    THEN INSERT (CorrectionMethodId, Code, Description) VALUES (s.CorrectionMethodId, s.Code, s.Description);
GO
