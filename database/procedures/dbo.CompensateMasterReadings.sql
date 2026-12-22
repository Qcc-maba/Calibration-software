/*
    dbo.CompensateMasterReadings                                                        MBA-1118
    ---------------------------------------------------------------------------------------------
    Every reading of an imported logger file, after the master's certificate. Read-only.

    Live logger readings reach the app already compensated: the station (VCT) corrects each one
    against the logger's certificate before sending it (MBA-1007), and the app stores the graph as
    it is. A file imported in the wizard (Import -> Pointer) never passes through the station, so
    its readings reached the graph, the summary, the saved cycle points and the report raw. On the
    MBA-950 test (line 6236, Pointer sample, loggers 30-1161..1169) 30-1161 showed T 26.05 / RH
    31.25 where the certificates give 26.19 / 26.42; RH was off by 3.6 to 5.0 percent RH.

    The app now sends the whole file here once, at import, and puts the answers on the graph in
    place of the raw readings, doing the station's job. The summary judges channels by their
    min/max, stability and marker results, not only by the mean, so every sample is compensated,
    not just a cycle's mean.

    The answers are the sensors table's: dbo.fnMasterValueAfterCorrection for temperature, then
    dbo.fnHumidityAfterCorrection at the paired temperature AFTER its own compensation (MBA-950),
    exactly as dbo.GetMasterValuesAfterCorrection. That procedure is not reused because it finds
    each RH row's partner with a scan over every row, recomputing the partner's temperature for
    each candidate: fine for a table of twenty rows, quadratic for a file. Here:
      - a MABA number is resolved to a device once, through dbo.fnDeviceForMabaId (MBA-1019);
        a number two active devices share gets none, and an old number of a merged device
        answers only for its own quantity;
      - each distinct (device, temperature reading) is compensated once;
      - RH finds its temperature by grouping on the pair key, not by a correlated scan;
      - each distinct (device, compensated temperature, RH reading) is compensated once.
    Logger readings repeat a lot (fixed resolution), so the work is far below one call per sample.

    @Data   JSON array, one entry per sample:
              [{"K":0,"M":"30-1161","Q":"T","R":26.05,"P":"30-1161|1734856800000"}, ...]
            K   integer, unique in the call; echoed back
            M   the master's MABA number
            Q   'T' (temperature, °C) or 'RH' (relative humidity, percent RH)
            R   the raw reading; null = no reading (answered with no value)
            P   optional pair key: the temperature and RH samples of one logger in one row of the
                file share it. An RH sample is compensated at the compensated temperature of the
                temperature sample with the same key; with none, or with two that differ, it gets
                no temperature (a points certificate then answers needs-temperature) - two
                temperatures are not guessed between.

    One row per entry, in K order:
      K
      MeasurementDevicesId   NULL = no device for that number and quantity: not an active
                             device, two active devices share it, or an old number of a merged
                             device read in the other quantity
      IsHumidity
      HasCertificate         the device has a current certificate for that quantity (NULL = no device)
      Value                  the reading after compensation (CorrectedExact); NULL = nothing to
                             compensate with: no device, no certificate, no reading, or RH whose
                             points certificate needs a temperature it did not get
      OutOfRange             the reading lies outside the certificate's points
      Extrapolated           the deviation was extrapolated
      TemperatureUsed        RH only: the temperature the humidity certificate was read at

    Covered by database/tests/Test-CompensateMasterReadings.sql.
*/
CREATE OR ALTER PROCEDURE dbo.CompensateMasterReadings
    @Data NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;

    IF ISJSON(@Data) = 0
        THROW 51000, 'Data is not valid JSON.', 1;

    /* %RH is 3 on STAGE and 4 on PROD: resolved by name, as the read procedures do */
    DECLARE @RhId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);
    DECLARE @TempId INT = (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = NCHAR(176) + N'C' ORDER BY ID);

    DROP TABLE IF EXISTS #Sample;
    CREATE TABLE #Sample
    (
        K        INT           NOT NULL,
        MabaID   NVARCHAR(50)  COLLATE DATABASE_DEFAULT NULL,
        Q        NVARCHAR(4)   COLLATE DATABASE_DEFAULT NULL,
        Reading  DECIMAL(18,6) NULL,
        PairKey  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
        DeviceId INT           NULL,
        IsRh     AS CAST(CASE WHEN Q = N'RH' THEN 1 ELSE 0 END AS BIT)
    );

    /* R is read as FLOAT: JSON.stringify writes very small or large numbers in exponent form
       (1e-7), which DECIMAL cannot read; one such value must not fail the whole file. A value
       DECIMAL(18,6) cannot hold is no reading (review of #154). */
    INSERT INTO #Sample (K, MabaID, Q, Reading, PairKey)
    SELECT j.K, NULLIF(LTRIM(RTRIM(j.M)), N''), UPPER(LTRIM(RTRIM(j.Q))), TRY_CAST(j.R AS DECIMAL(18,6)), NULLIF(j.P, N'')
    FROM OPENJSON(@Data)
    WITH (K INT           '$.K',
          M NVARCHAR(50)  '$.M',
          Q NVARCHAR(4)   '$.Q',
          R FLOAT         '$.R',
          P NVARCHAR(100) '$.P') AS j;

    IF EXISTS (SELECT 1 FROM #Sample WHERE K IS NULL)
        THROW 51000, 'Every sample needs a K.', 1;
    IF EXISTS (SELECT 1 FROM #Sample GROUP BY K HAVING COUNT(*) > 1)
        THROW 51000, 'K must be unique.', 1;
    IF EXISTS (SELECT 1 FROM #Sample WHERE Q IS NULL OR Q NOT IN (N'T', N'RH'))
        THROW 51000, 'Q must be T or RH.', 1;

    CREATE UNIQUE CLUSTERED INDEX IX_Sample_K ON #Sample (K);

    /* each MABA number once. Two active devices with the same number are not guessed between:
       no device, as in GetMasterValuesAfterCorrection (fnDeviceForMabaId alone would take the
       lowest id; the PROD-derived local copy has 36 such numbers on 112 devices - review of #154).
       An old number of a merged device (MBA-1019) answers only for its own quantity. */
    DROP TABLE IF EXISTS #Device;
    SELECT n.MabaID,
           MeasurementDevicesId = CASE WHEN d.ViaLegacyMabaID = 0
                                        AND (SELECT COUNT(*) FROM dbo.MeasurementDevices AS md
                                             WHERE md.MabaID = n.MabaID AND md.IsDeleted = 0) > 1 THEN NULL
                                       ELSE d.MeasurementDevicesId END,
           LegacyMeasurementId = d.MeasurementId
    INTO #Device
    FROM (SELECT DISTINCT MabaID FROM #Sample WHERE MabaID IS NOT NULL) AS n
    OUTER APPLY dbo.fnDeviceForMabaId(n.MabaID) AS d;
    CREATE UNIQUE CLUSTERED INDEX IX_Device ON #Device (MabaID);

    UPDATE s
    SET DeviceId = CASE WHEN dv.LegacyMeasurementId IS NOT NULL
                         AND dv.LegacyMeasurementId <> IIF(s.IsRh = 1, @RhId, @TempId) THEN NULL
                        ELSE dv.MeasurementDevicesId END
    FROM #Sample AS s
    JOIN #Device AS dv ON dv.MabaID = s.MabaID;

    /* whether each device has a current certificate for the quantity it is read in */
    DROP TABLE IF EXISTS #Cert;
    SELECT x.DeviceId, x.IsRh,
           HasCertificate = CAST(CASE WHEN EXISTS (SELECT 1 FROM dbo.fnCurrentDeviceCorrectionSet(
                                                        x.DeviceId, IIF(x.IsRh = 1, @RhId, @TempId)))
                                      THEN 1 ELSE 0 END AS BIT)
    INTO #Cert
    FROM (SELECT DISTINCT DeviceId, IsRh FROM #Sample WHERE DeviceId IS NOT NULL) AS x;

    /* each distinct temperature reading once */
    DROP TABLE IF EXISTS #Temp;
    SELECT x.DeviceId, x.Reading, f.CorrectedExact, f.OutOfRange, f.Extrapolated
    INTO #Temp
    FROM (SELECT DISTINCT s.DeviceId, s.Reading
          FROM #Sample AS s
          WHERE s.IsRh = 0 AND s.Reading IS NOT NULL AND s.DeviceId IS NOT NULL) AS x
    OUTER APPLY dbo.fnMasterValueAfterCorrection(x.DeviceId, x.Reading, @TempId) AS f;
    CREATE UNIQUE CLUSTERED INDEX IX_Temp ON #Temp (DeviceId, Reading);

    /* the temperature of each pair key, compensated (NULL when it has no certificate, as in
       GetMasterValuesAfterCorrection). A key whose temperature samples differ (another device or
       another reading) has none; the same reading twice is still one temperature (review of #154). */
    DROP TABLE IF EXISTS #PairTemp;
    SELECT s.PairKey, TemperatureAfter = MIN(t.CorrectedExact)
    INTO #PairTemp
    FROM #Sample AS s
    LEFT JOIN #Temp AS t ON t.DeviceId = s.DeviceId AND t.Reading = s.Reading
    WHERE s.IsRh = 0 AND s.PairKey IS NOT NULL
    GROUP BY s.PairKey
    HAVING COUNT(DISTINCT CONCAT(s.DeviceId, N'|', s.Reading)) = 1;
    CREATE UNIQUE CLUSTERED INDEX IX_PairTemp ON #PairTemp (PairKey);

    /* each distinct (device, compensated temperature, RH reading) once */
    DROP TABLE IF EXISTS #RhIn;
    SELECT s.K, s.DeviceId, s.Reading, p.TemperatureAfter
    INTO #RhIn
    FROM #Sample AS s
    LEFT JOIN #PairTemp AS p ON p.PairKey = s.PairKey
    WHERE s.IsRh = 1 AND s.Reading IS NOT NULL AND s.DeviceId IS NOT NULL;

    DROP TABLE IF EXISTS #Rh;
    SELECT x.DeviceId, x.TemperatureAfter, x.Reading,
           h.CorrectedExact, h.OutOfRange, h.Extrapolated, h.TemperatureUsed
    INTO #Rh
    FROM (SELECT DISTINCT DeviceId, TemperatureAfter, Reading FROM #RhIn) AS x
    OUTER APPLY dbo.fnHumidityAfterCorrection(x.DeviceId, x.TemperatureAfter, x.Reading) AS h;

    SELECT s.K,
           MeasurementDevicesId = s.DeviceId,
           IsHumidity           = s.IsRh,
           HasCertificate       = c.HasCertificate,
           Value                = IIF(s.IsRh = 1, h.CorrectedExact, t.CorrectedExact),
           OutOfRange           = IIF(s.IsRh = 1, h.OutOfRange, t.OutOfRange),
           Extrapolated         = IIF(s.IsRh = 1, h.Extrapolated, t.Extrapolated),
           TemperatureUsed      = h.TemperatureUsed
    FROM #Sample AS s
    LEFT JOIN #Cert AS c ON c.DeviceId = s.DeviceId AND c.IsRh = s.IsRh
    LEFT JOIN #Temp AS t
           ON s.IsRh = 0 AND t.DeviceId = s.DeviceId AND t.Reading = s.Reading
    LEFT JOIN #RhIn AS r ON s.IsRh = 1 AND r.K = s.K
    /* NULL temperatures must match too: DISTINCT kept them as one group */
    LEFT JOIN #Rh AS h
           ON h.DeviceId = r.DeviceId AND h.Reading = r.Reading
          AND (h.TemperatureAfter = r.TemperatureAfter OR (h.TemperatureAfter IS NULL AND r.TemperatureAfter IS NULL))
    ORDER BY s.K;
END;
GO
