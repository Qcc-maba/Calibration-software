/*
    dbo.GetCalibrationValuesForManyOrderDetailItems                                     MBA-811
    ---------------------------------------------------------------------------------------------
    Feeds the sensor calibration wizard.

    MasterValueAfterCorrection ("מד אב אחרי קיזוז") used to be the literal string '0_mocked_val',
    which is what was reaching the screen on STAGE as MOCKED_VAL_0. It now comes from
    dbo.fnMasterValueAfterCorrection - a port of CalcDeviationForTemperature from the Hydra/VCT C#,
    so the wizard and the logger cannot disagree.

    It returns NULL, and the screen a dash, in two cases that are both correct: the master has no
    certificate on file, or it is a temperature+humidity master, whose compensation is a 2D
    interpolation our range-shaped correction data cannot feed yet (see
    dbo.fnHumidityAfterCorrection).

    DriftFromLastCalibration was the same literal and is now a typed NULL. It is still
    unimplemented - working it out needs a decision about what "last calibration" means for a
    given device and measurement point - but a NULL is honest where a string was not.

    Checked on STAGE: master 31-77 reading 23.0 returns 23.001792, which is 23.0 minus the
    deviation interpolated between its points at 0.018 (-0.080) and 49.963 (+0.090005).

    MBA-950: RH rows are compensated by dbo.fnHumidityAfterCorrection with the compensated
    temperature of their pair's temperature row - identical to the singular procedure, whose
    header explains it. PairId is now returned here too.

    MBA-895: MasterValueIsCompensated, a value sent from the sensor graph already after the offset -
    identical to the singular procedure, whose header explains it.

    MBA-819: a Simulation line's master reading is used as typed, decided from the category -
    identical to the singular procedure, whose header explains it.
*/
-- =============================================
-- Proc:        dbo.GetCalibrationValuesForManyOrderDetailItems
-- Jira:        the calibration wizard's `sensors.getCalibrationValuesForManyOrderDetailItems`
--
-- WHY: the front-end deployed on 2026-08-13 calls a batch version of
-- dbo.GetCalibrationValuesForOrderDetailItem, but only the SINGULAR proc existed — on STAGE and on
-- PROD. Every call failed, which is the 400 that survived every other fix on stg.qcc.co.il.
--
-- This is the singular proc's query, unchanged, with three differences:
--   1. it takes a LIST of OrderDetailsItemIds instead of one (comma separated, the convention used
--      by @OrderWorkPlanIds / @EquipmentIds / @AssignedCalibratorsIds elsewhere in this database);
--   2. OrderDetailsItemId and OrderDetailId are RETURNED as the first two columns, so the caller can
--      group the flat result back per (line, item) - a batch endpoint is useless without them;
--   3. @OrderDetailIds is optional. The singular proc also filters on OrderDetailId. Neither id is
--      unique alone (OrderDetailId 58 exists on two different work plans; see MBA-1133 below for an
--      item id on two lines), so a caller filters the result on the returned
--      (OrderDetailId, OrderDetailsItemId) pair. The list filters each id separately and cannot do that.
--
-- The per-item pairing of measurement points to environmental conditions is unchanged: both sides
-- are numbered with ROW_NUMBER() PARTITION BY OrderDetailsItemId and FULL OUTER JOINed on
-- (OrderDetailsItemId, rn), so batching cannot mix rows between items.
--
-- MBA-1133: OrderDetailId is returned because OrderDetailsItemId is not unique either (item 112 is
-- on lines 54 and 163 on STAGE). Asked for item 112 alone, this procedure returns one row per line
-- (2) where the singular procedure, called with (54, 112), returns 1 - the "52 rows vs 51" in the
-- ticket. @OrderDetailIds cannot fix it in general: it filters each list separately, so asking for
-- (54, 112) and (163, 200) together still returns (163, 112). The app's batch endpoint therefore
-- keeps only the (OrderDetailId, OrderDetailsItemId) pairs it asked for, which needs this column.
-- The points themselves are joined by item id only, in both procedures, so both lines of a
-- duplicated item show the same points; that is unchanged.
--
-- Called by the app's sensors.getCalibrationValuesForManyOrderDetailItems since MBA-1133, with
-- @OrderDetailsItemIds only, once for the items and once for their previous items (drift).
-- Its output must stay row for row identical to the singular procedure's, per (line, item).
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[GetCalibrationValuesForManyOrderDetailItems]
    @OrderDetailsItemIds NVARCHAR(MAX),
    @OrderDetailIds      NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @items TABLE(OrderDetailsItemId INT PRIMARY KEY);
    INSERT INTO @items(OrderDetailsItemId)
    SELECT DISTINCT TRY_CONVERT(INT, LTRIM(RTRIM(value)))
    FROM STRING_SPLIT(ISNULL(@OrderDetailsItemIds, N''), ',')
    WHERE LTRIM(RTRIM(value)) <> N''            -- TRY_CONVERT(INT, N'') returns 0, not NULL:
      AND TRY_CONVERT(INT, LTRIM(RTRIM(value))) IS NOT NULL;   -- without this an empty list becomes {0}

    DECLARE @details TABLE(OrderDetailId INT PRIMARY KEY);
    INSERT INTO @details(OrderDetailId)
    SELECT DISTINCT TRY_CONVERT(INT, LTRIM(RTRIM(value)))
    FROM STRING_SPLIT(ISNULL(@OrderDetailIds, N''), ',')
    WHERE LTRIM(RTRIM(value)) <> N''            -- TRY_CONVERT(INT, N'') returns 0, not NULL:
      AND TRY_CONVERT(INT, LTRIM(RTRIM(value))) IS NOT NULL;   -- without this an empty list becomes {0}

    SELECT
         itm.[OrderDetailsItemId]
        ,itm.[OrderDetailId]
        ,COALESCE(combined.[MbaReportNumber], itm.[MbaReportNumber]) as [MbaReportNumber]
        ,COALESCE(combined.[SerialNumber], itm.[SerialNumber]) as [SerialNumber]
        ,itm.[UnitUnderTestValue]
        ,itm.[MeasurementUnitId] as UUTId
        ,mdu4.[ShortNameHe] as UUTDescription
        ,N'P' + CAST(combined.[ChannelNumber] as NVARCHAR(30)) as [ChannelNumber]
        ,combined.[SensorMeasurementDeviceId]
        ,md.[MabaID] AS MasterSensorMabaID
        ,md.ID as [MeasurementDeviceId]
        ,combined.[Tolerance]
        ,combined.[NominalValue]
        ,wp.[OrderNumber]
        ,combined.[MasterValue]
        ,combined.[MasterValueUnitId]
        ,mdu.[ShortNameHe] as MasterValueUnitDescription
        /* The display value: the reading's own precision, but never fewer than 3 decimals.
           Rounding purely to the input erased the correction - 23 came back as 23. Full
           precision is still available as MasterValueAfterCorrectionExact. */
        ,cmp.Corrected      as [MasterValueAfterCorrection]
        ,cmp.CorrectedExact as [MasterValueAfterCorrectionExact]
        /* MBA-475: is the calibrator driving the master outside its own working range?
           This is a DIFFERENT question from mvc.OutOfRange, which asks whether the reading fell
           outside the CERTIFICATE and the deviation had to be clamped. A master can be well
           inside its working range and still beyond its last calibrated point, and the reverse.
           The threshold is the fixed 10 units the ticket specifies - range -80..200, reading 220,
           20 beyond, so highlighted. It is written once, here and in the Many variant. */
        ,md.WorkRangeMin as [SensorRangeMin]
        ,md.WorkRangeMax as [SensorRangeMax]
        ,CAST(CASE WHEN md.WorkRangeMin IS NULL OR md.WorkRangeMax IS NULL THEN NULL
                   WHEN combined.[MasterValue] IS NULL THEN NULL
                   WHEN combined.[MasterValue] > md.WorkRangeMax + 10 THEN 1
                   WHEN combined.[MasterValue] < md.WorkRangeMin - 10 THEN 1
                   ELSE 0 END AS BIT) as [OutOfSensorRange]
        ,CAST(CASE WHEN md.WorkRangeMin IS NULL OR md.WorkRangeMax IS NULL THEN NULL
                   WHEN combined.[MasterValue] > md.WorkRangeMax THEN combined.[MasterValue] - md.WorkRangeMax
                   WHEN combined.[MasterValue] < md.WorkRangeMin THEN md.WorkRangeMin - combined.[MasterValue]
                   ELSE 0 END AS DECIMAL(18,6)) as [BeyondSensorRangeBy]
        /* and whether the compensation itself had to extrapolate */
        ,cmp.OutOfRange   as [BeyondCertificateRange]
        ,cmp.Extrapolated as [DeviationExtrapolated]
        ,cmp.CertificateTop      as [CertificateTop]
        /*  MBA-950: a master with no certificate has not been calibrated itself and must not be
            used silently. 5 of the 19 masters in use on STAGE are in that state, covering 206
            measurement points, and all of them are temperature-and-humidity instruments.
            NULL means no master is assigned to the row at all - a different thing from an
            uncalibrated one, and the screen should say so differently. */
        ,CAST(CASE WHEN combined.[SensorMeasurementDeviceId] IS NULL THEN NULL
                   /* MBA-950: any live certificate, of any quantity or shape */
                   WHEN EXISTS (SELECT 1 FROM dbo.DeviceCorrectionSets AS dcs
                                WHERE dcs.MeasurementDevicesId = md.ID
                                  AND dcs.IsDeleted = 0) THEN 1
                   ELSE 0 END AS BIT) as [MasterHasCertificate]
        ,cmp.LastCalibratedPoint as [LastCalibratedPoint]
        /* MBA-475: whether this instrument is permitted to go out of range at all, from the
           kyulan registry. 328 instruments permit neither end; for those, any overshoot may
           deserve the highlight rather than only one past 10. */
        ,md.AllowMinOutOfRange as [AllowMinOutOfRange]
        ,md.AllowMaxOutOfRange as [AllowMaxOutOfRange]
        ,combined.MeasuredValue
        ,combined.MeasuredValueUnitId
        ,mdu3.[ShortNameHe] as MeasuredUUTDescription
        ,combined.[AdditionalValue]
        ,combined.[AdditionalValueUnitId]
        ,mdu2.[ShortNameHe] as AdditionalUUTDescription
        ,combined.[MasterValue] - combined.[NominalValue] as [Deviation]
        ,((combined.[MasterValue] - combined.[NominalValue])/COALESCE(NULLIF(combined.[Tolerance],0),1))*100 as AllowedDeviation
        ,combined.[UncertancyValue]
        /* MBA-811: still unimplemented, but a typed NULL rather than a string that reaches the
           screen as text. Computing it needs a decision on what "last calibration" means for
           this device and point - raised separately. */
        ,CAST(NULL AS DECIMAL(18,6)) as DriftFromLastCalibration
        ,combined.StabilityValue
        ,combined.[MeasurmentPointsToOrderDetailsItemId]
        ,combined.[PairId]
        /* MBA-1094: the id the station gave a row it created, so its journal finds the row again */
        ,combined.[ClientRowId]
        /*  MBA-950: does the master hold a correction for THIS ROW'S quantity, in its newest
            certificate? The screen allows an RH row without compensation only when this is 0 - the
            master really has nothing to compensate it with - instead of for any RH row with a master.
            NULL: no master on the row. For a row whose quantity is unknown (no unit), any curve counts. */
        ,CAST(CASE WHEN md.ID IS NULL THEN NULL
                   /* MBA-950: the certificate the compensation itself would use - one rule, one place */
                   WHEN EXISTS (SELECT 1 FROM dbo.fnCurrentDeviceCorrectionSet(md.ID, q.QuantityId)) THEN 1
                   ELSE 0 END AS BIT) as [MasterHasCorrectionForQuantity]
        /* where the compensated value came from: 'curve' (a one-axis certificate), or for RH rows
           'points' | 'curve-humidity' (see dbo.fnHumidityAfterCorrection) */
        ,cmp.Source as [CompensationSource]
        ,cmp.Method as [CompensationMethod]
        /* the master temperature, after its own compensation, that an RH row was compensated at */
        ,cmp.TemperatureUsed as [HumidityTemperatureInput]
        /* MBA-895: 1 = MasterValue was sent from the sensor graph, already after the offset, and is
           returned as the value after offset as it is */
        ,CAST(flg.IsCompensated AS BIT) as [MasterValueIsCompensated]
    FROM [dbo].[OrderDetailsItems] as itm
    JOIN @items AS want ON want.OrderDetailsItemId = itm.OrderDetailsItemId
    JOIN [dbo].[OrderDetails] as od ON itm.OrderDetailId = od.OrderDetailId
    JOIN [dbo].[OrderWorkPlans] as wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
    LEFT JOIN (
        SELECT
            COALESCE(mpo.OrderDetailsItemId, evnc.OrderDetailsItemId) as OrderDetailsItemId,
            mpo.ChannelNumber,
            mpo.SensorMeasurementDeviceId,
            mpo.MasterValue,
            mpo.MasterValueUnitId,
            mpo.MeasuredValue,
            mpo.MeasuredValueUnitId,
            mpo.AdditionalValue,
            mpo.AdditionalValueUnitId,
            mpo.UncertancyValue,
            mpo.StabilityValue,
            mpo.MeasurmentPointsToOrderDetailsItemId,
            mpo.SerialNumber,
            mpo.MbaReportNumber,
            mpo.PairId,
            mpo.ClientRowId,
            mpo.MasterValueIsCompensated,
            COALESCE(mpo.Tolerance, evnc.Tolerance) as Tolerance,
            COALESCE(mpo.NominalValue, evnc.NominalValue) as NominalValue
        FROM (
            SELECT *,
                   ROW_NUMBER() OVER(PARTITION BY OrderDetailsItemId ORDER BY MeasurmentPointsToOrderDetailsItemId) as rn
            FROM [dbo].[MeasurmentPointsToOrderDetailsItems]
            WHERE IsDeleted = 0
              AND OrderDetailsItemId IN (SELECT OrderDetailsItemId FROM @items)
        ) mpo
        FULL OUTER JOIN (
            SELECT *,
                   ROW_NUMBER() OVER(PARTITION BY OrderDetailsItemId ORDER BY NominalValue, CreateDate) as rn
            FROM [dbo].[CalibrationEnvironmentalConditions]
            WHERE IsDeleted = 0
              AND OrderDetailsItemId IN (SELECT OrderDetailsItemId FROM @items)
        ) evnc ON mpo.OrderDetailsItemId = evnc.OrderDetailsItemId AND mpo.rn = evnc.rn
    ) as combined ON itm.OrderDetailsItemId = combined.OrderDetailsItemId
    LEFT JOIN [dbo].[MeasurementDeviceUnits] as mdu  ON combined.[MasterValueUnitId] = mdu.[MeasurementDeviceUnitId]
    LEFT JOIN [dbo].[MeasurementDeviceUnits] as mdu2 ON combined.[AdditionalValueUnitId] = mdu2.[MeasurementDeviceUnitId]
    LEFT JOIN [dbo].[MeasurementDeviceUnits] as mdu3 ON combined.MeasuredValueUnitId = mdu3.[MeasurementDeviceUnitId]
    LEFT JOIN [dbo].[MeasurementDeviceUnits] as mdu4 ON itm.MeasurementUnitId = mdu4.[MeasurementDeviceUnitId]
    LEFT JOIN [dbo].[MeasurementDevices] as md ON md.ID = combined.[SensorMeasurementDeviceId]
    /* MBA-811: the master reading with its certificate deviation applied. Returns NULL for a
       master with no certificate, and for a temperature+humidity master - that one needs the
       2D interpolation in dbo.fnHumidityAfterCorrection, which our range-shaped correction
       data cannot feed yet. NULL is honest; the screen shows a dash. */
    /*  MBA-950: ask for THIS ROW'S quantity, not "whichever the master has most of".
        A probe measuring temperature and humidity produces two rows against one master. Passing
        NULL let the function pick the better-covered curve, so both rows got the temperature
        answer - and the humidity row displayed the temperature's compensated value labelled '%'.
        Seen on master 21-554: a TC-K field probe with four temperature certificates and no
        humidity certificate at all, showing 149.14 as a humidity reading.

        The quantity is resolved from the row's own unit BY NAME rather than by id, because
        dbo.Measurements is not numbered the same on the two servers - %RH is 3 on STAGE and 4 on
        PROD, °C is 4 and 5. Matching '°C' to '°C' is correct on both.

        Where the master holds no certificate for that quantity the function now returns nothing,
        which is the honest answer: MasterValueAfterCorrection is NULL and the screen shows a dash
        instead of the other quantity's number.

        MBA-802: kept identical to the singular procedure - with no MasterValueUnitId, the row's own
        MeasuredValueUnitId says the quantity, so the RH row of a sensors-table pair is not given a
        temperature curve.  */
    /*  the row's quantity, from its master unit or else its measured unit, resolved BY NAME */
    OUTER APPLY (SELECT QuantityId = qm.ID,
                        IsHumidity = CASE WHEN LTRIM(RTRIM(qm.NameEn)) = N'%RH' THEN 1 ELSE 0 END
                 FROM (SELECT TOP (1) m.ID, m.NameEn
                       FROM dbo.Measurements AS m
                       JOIN dbo.MeasurementDeviceUnits AS u
                         ON LTRIM(RTRIM(u.ShortNameEn)) = LTRIM(RTRIM(m.NameEn))
                        AND ISNULL(u.IsDeleted, 0) = 0
                       WHERE u.MeasurementDeviceUnitId = COALESCE(combined.[MasterValueUnitId], combined.[MeasuredValueUnitId])) AS qm) AS q
    /*  MBA-895: a value sent from the sensor graph is already after the master's offset. It is
        returned as the value after offset as it is (cmp below), and the certificate is not applied
        again. The functions still run on it, for the certificate-coverage columns only
        (BeyondCertificateRange, DeviationExtrapolated, CertificateTop, LastCalibratedPoint): a
        sent value past the certificate is as far outside it as a typed one (review of PR #99). */
    CROSS APPLY (SELECT IsCompensated = CASE WHEN combined.[MasterValueIsCompensated] = 1
                                              AND combined.[MasterValue] IS NOT NULL THEN 1 ELSE 0 END) AS flg
    /*  MBA-819 (Nofar, Jira 39292): a Simulation master is not corrected - its correction would come
        from the instrument's Electronics certificate, which no system holds yet, and the old temperature
        certificates of these instruments must not be used. The reading is the value after offset as it
        is, and a master with no correction does not hold the line back. Decided here from the line's
        category on every read, not stored: a line moved off Simulation is corrected again, and rows saved
        before this change need no update. MasterValueIsCompensated above stays the stored flag (MBA-895
        only), so the app never writes this back. SecondaryCategories.ID 7 = Simulation on STAGE and PROD
        (checked 2026-12-23); the name is Hebrew only, and Hebrew literals do not survive every deploy path. */
    CROSS APPLY (SELECT AsTyped = CASE WHEN flg.IsCompensated = 1 THEN 1
                                       WHEN od.SecondaryCategoryId = 7 AND combined.[MasterValue] IS NOT NULL THEN 1
                                       ELSE 0 END) AS asis
    OUTER APPLY dbo.fnMasterValueAfterCorrection(
        CASE WHEN ISNULL(q.IsHumidity, 0) = 0 THEN md.ID END,
        combined.[MasterValue],
        q.QuantityId) AS mvc
    /*  MBA-950: an RH row's temperature input - the other row of its pair, compensated against
        that row's own master. Only looked up for RH rows. */
    OUTER APPLY (SELECT TOP (1) p.SensorMeasurementDeviceId, p.MasterValue, p.MasterValueIsCompensated
                 FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                 WHERE q.IsHumidity = 1
                   AND combined.[PairId] IS NOT NULL
                   AND p.OrderDetailsItemId = combined.[OrderDetailsItemId]
                   AND p.PairId = combined.[PairId]
                   AND p.IsDeleted = 0
                   AND p.MeasurmentPointsToOrderDetailsItemId <> combined.[MeasurmentPointsToOrderDetailsItemId]
                   /* never an RH row: the same rule as dbo.GetMasterValuesAfterCorrection */
                   AND NOT EXISTS (SELECT 1
                                   FROM dbo.MeasurementDeviceUnits AS pu
                                   JOIN dbo.Measurements AS pm
                                     ON LTRIM(RTRIM(pm.NameEn)) = LTRIM(RTRIM(pu.ShortNameEn))
                                   WHERE pu.MeasurementDeviceUnitId = COALESCE(p.MasterValueUnitId, p.MeasuredValueUnitId)
                                     AND ISNULL(pu.IsDeleted, 0) = 0
                                     AND LTRIM(RTRIM(pm.NameEn)) = N'%RH')
                 ORDER BY p.MeasurmentPointsToOrderDetailsItemId) AS pr
    OUTER APPLY dbo.fnMasterValueAfterCorrection(
        pr.SensorMeasurementDeviceId,
        pr.MasterValue,
        (SELECT TOP (1) ID FROM dbo.Measurements WHERE LTRIM(RTRIM(NameEn)) = N'°C' ORDER BY ID)) AS prt
    OUTER APPLY dbo.fnHumidityAfterCorrection(
        CASE WHEN q.IsHumidity = 1 THEN md.ID END,
        /* MBA-895: a pair temperature sent from the graph is already compensated */
        IIF(pr.MasterValueIsCompensated = 1, pr.MasterValue, prt.CorrectedExact),
        combined.[MasterValue]) AS hum
    /*  one set of compensation columns, from whichever function answers for the row's quantity -
        or, MBA-895, the stored value itself when it is already after the offset. MBA-819: a row used
        as typed only because the line is Simulation is not judged against the certificate at all, so
        its coverage columns are NULL (review of CS #163); a sent value (MBA-895) keeps them. */
    CROSS APPLY (SELECT Corrected           = CASE WHEN asis.AsTyped = 1 THEN combined.[MasterValue]
                                                   ELSE IIF(q.IsHumidity = 1, hum.Corrected, mvc.Corrected) END,
                        CorrectedExact      = CASE WHEN asis.AsTyped = 1 THEN combined.[MasterValue]
                                                   ELSE IIF(q.IsHumidity = 1, hum.CorrectedExact, mvc.CorrectedExact) END,
                        OutOfRange          = CASE WHEN asis.AsTyped = 1 AND flg.IsCompensated = 0 THEN NULL
                                                   ELSE IIF(q.IsHumidity = 1, hum.OutOfRange, mvc.OutOfRange) END,
                        Extrapolated        = CASE WHEN asis.AsTyped = 1 AND flg.IsCompensated = 0 THEN NULL
                                                   ELSE IIF(q.IsHumidity = 1, hum.Extrapolated, mvc.Extrapolated) END,
                        CertificateTop      = CASE WHEN asis.AsTyped = 1 AND flg.IsCompensated = 0 THEN NULL
                                                   ELSE IIF(q.IsHumidity = 1, hum.CertificateTop, mvc.CertificateTop) END,
                        LastCalibratedPoint = CASE WHEN asis.AsTyped = 1 AND flg.IsCompensated = 0 THEN NULL
                                                   ELSE IIF(q.IsHumidity = 1, hum.LastCalibratedPoint, mvc.LastCalibratedPoint) END,
                        Source              = CASE WHEN flg.IsCompensated = 1 THEN N'sent-after-offset'
                                                   WHEN asis.AsTyped = 1 THEN N'simulation-as-typed'
                                                   ELSE IIF(q.IsHumidity = 1, hum.Source,
                                                            IIF(mvc.Deviation IS NOT NULL, N'curve', NULL)) END,
                        Method              = CASE WHEN asis.AsTyped = 1 THEN N'none'
                                                   ELSE IIF(q.IsHumidity = 1, hum.Method,
                                                            IIF(mvc.Deviation IS NOT NULL, N'range', NULL)) END,
                        TemperatureUsed     = CASE WHEN asis.AsTyped = 1 THEN NULL
                                                   ELSE IIF(q.IsHumidity = 1, hum.TemperatureUsed, NULL) END) AS cmp
    /* the third argument is passed explicitly: an inline table-valued function does not
       apply parameter defaults the way a stored procedure does, and omitting it fails the
       whole call with "an insufficient number of arguments". */
    WHERE (NOT EXISTS (SELECT 1 FROM @details) OR itm.OrderDetailId IN (SELECT OrderDetailId FROM @details))
    ORDER BY itm.[OrderDetailsItemId], itm.[OrderDetailId], combined.[MeasurmentPointsToOrderDetailsItemId], combined.NominalValue;
END
