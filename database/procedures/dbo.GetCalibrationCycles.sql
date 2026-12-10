/*
    dbo.GetCalibrationCycles                                                  MBA-623, MBA-980
    ---------------------------------------------------------------------------------------------
    The calibration cycles of one device (order line item), oldest first, or only the latest.

    MBA-623: the app used to recover a cycle's reference documents by searching this procedure's
    comma-joined names for each document's name - which broke on any rename, and on names that
    themselves contain a comma ("ASTM D1238, ISO 1133"). It now gets the ids
    (SpecificationReferenceIds) and resolves them itself. The names are still returned, in the
    order the documents were chosen and joined with ' + ' as the report prints them, Hebrew in
    SpecificationReferences and English in SpecificationReferencesEn, for documents the picker no
    longer offers (soft-deleted ones are not in dbo.GetAllSpecificationReferences).

    MBA-980: also returns the cycle's chamber settings - ToleranceValue, ToleranceStart,
    ToleranceEnd, Resolution, Uncertainty, StabilityThreshold, UniformityThreshold - NULL where not
    set. They are saved by dbo.SaveCalibrationCycleSettings.

    MBA-980 (15/11): and the rest of the Summary screen - DisplayValue, DisplayResolution,
    IsDisplayEnabled, IsTargetValueEnabled, ControllerTypeStatusId, ControllerManufacturer,
    ControllerModel, CalculationResolution - also NULL where not set.

    MBA-800: and the cycle's second measured value (RH in a Temperature + RH chamber) -
    SecondaryUnitId, SecondaryUnitName (ShortNameEn, e.g. %RH), SecondaryTestedValue and the
    Secondary* Summary settings, saved by dbo.SaveCalibrationCycleSecondarySettings. All NULL on a
    cycle without a second set point.

    MBA-1012: and CycleUid, the cycle's own id (dbo.CalibrationCycles.CycleUid), which the app keeps
    as the cycle's id so the station journal's events can name it. Deploy
    database/schema/dbo.CalibrationCycles.CycleUid.sql first: without the column this procedure does
    not compile (207).
*/
CREATE OR ALTER PROCEDURE [dbo].[GetCalibrationCycles]
@OrderDetailsItemId INT,
@ShowOnlyLatest BIT = 0
/*
EXEC [dbo].[GetCalibrationCycles]
@OrderDetailsItemId = 3077,
@ShowOnlyLatest = 1
*/
AS
BEGIN
SET NOCOUNT ON;

WITH ds
AS
(
SELECT
	 cc.[OrderDetailsItemId]
	,cc.[CalibrationCycleStartDate]
	,cc.[CalibrationCycleEndDate]
	,cc.[CalibrationCycleStatusId]
	,cc.[CreatedUserID]
	,cc.[CalibrationCycleName]
	,cc.[UnitId]
	,mu.[LongNameHe] as UnitName
	,cc.[TestedValue]
	,cc.[SpecificationReferenceIds]
	,sr.[SpecificationReferences]
	,sr.[SpecificationReferencesEn]
	,cc.[CalibrationCycleNameStatusId]
	,cc.[ToleranceValue]
	,cc.[ToleranceStart]
	,cc.[ToleranceEnd]
	,cc.[Resolution]
	,cc.[Uncertainty]
	,cc.[StabilityThreshold]
	,cc.[UniformityThreshold]
	,cc.[DisplayValue]
	,cc.[DisplayResolution]
	,cc.[IsDisplayEnabled]
	,cc.[IsTargetValueEnabled]
	,cc.[ControllerTypeStatusId]
	,cc.[ControllerManufacturer]
	,cc.[ControllerModel]
	,cc.[CalculationResolution]
	-- MBA-800: the cycle's second measured value (RH); NULL = no second set point
	,cc.[SecondaryUnitId]
	,smu.[ShortNameEn] as SecondaryUnitName
	,cc.[SecondaryTestedValue]
	,cc.[SecondaryToleranceValue]
	,cc.[SecondaryToleranceStart]
	,cc.[SecondaryToleranceEnd]
	,cc.[SecondaryResolution]
	,cc.[SecondaryUncertainty]
	,cc.[SecondaryStabilityThreshold]
	,cc.[SecondaryUniformityThreshold]
	,cc.[SecondaryDisplayValue]
	,cc.[SecondaryDisplayResolution]
	,cc.[SecondaryIsDisplayEnabled]
	,cc.[SecondaryIsTargetValueEnabled]
	,cc.[SecondaryCalculationResolution]
	,cc.[CycleUid] -- MBA-1012
	,ROW_NUMBER() OVER( PARTITION BY cc.[OrderDetailsItemId] ORDER BY [CalibrationCycleStartDate]) as CycleNumber
	,ROW_NUMBER() OVER( PARTITION BY cc.[OrderDetailsItemId] ORDER BY [CalibrationCycleStartDate] DESC) as LatestCycle
FROM [dbo].[CalibrationCycles] as cc
LEFT JOIN [dbo].[MeasurementDeviceUnits] as mu ON cc.[UnitId] = mu.MeasurementDeviceUnitId
LEFT JOIN [dbo].[MeasurementDeviceUnits] as smu ON cc.[SecondaryUnitId] = smu.MeasurementDeviceUnitId -- MBA-800
OUTER APPLY
(
SELECT STRING_AGG(r.[Name], ' + ') WITHIN GROUP (ORDER BY s.[ordinal]) as SpecificationReferences
      ,STRING_AGG(COALESCE(r.[NameEn], r.[Name]), ' + ') WITHIN GROUP (ORDER BY s.[ordinal]) as SpecificationReferencesEn
FROM STRING_SPLIT(cc.SpecificationReferenceIds, ',', 1) as s
JOIN [dbo].[SpecificationReference] as r ON r.[ID] = TRY_CAST(s.[value] AS INT)
) as sr
WHERE cc.[OrderDetailsItemId] = @OrderDetailsItemId AND cc.IsDeleted = 0
)
SELECT
	 ds.[OrderDetailsItemId]
	,ds.[CalibrationCycleStartDate]
	,ds.[CalibrationCycleEndDate]
	,ds.[CalibrationCycleStatusId]
	,ds.[CreatedUserID]
	,ds.[CycleNumber]
	,ds.[CalibrationCycleName]
	,ds.[UnitId]
	,ds.[UnitName]
	,ds.[TestedValue]
	,ds.[SpecificationReferenceIds]
	,ds.[SpecificationReferences]
	,ds.[SpecificationReferencesEn]
	,ds.[CalibrationCycleNameStatusId]
	,ds.[ToleranceValue]
	,ds.[ToleranceStart]
	,ds.[ToleranceEnd]
	,ds.[Resolution]
	,ds.[Uncertainty]
	,ds.[StabilityThreshold]
	,ds.[UniformityThreshold]
	,ds.[DisplayValue]
	,ds.[DisplayResolution]
	,ds.[IsDisplayEnabled]
	,ds.[IsTargetValueEnabled]
	,ds.[ControllerTypeStatusId]
	,ds.[ControllerManufacturer]
	,ds.[ControllerModel]
	,ds.[CalculationResolution]
	,ds.[SecondaryUnitId]
	,ds.[SecondaryUnitName]
	,ds.[SecondaryTestedValue]
	,ds.[SecondaryToleranceValue]
	,ds.[SecondaryToleranceStart]
	,ds.[SecondaryToleranceEnd]
	,ds.[SecondaryResolution]
	,ds.[SecondaryUncertainty]
	,ds.[SecondaryStabilityThreshold]
	,ds.[SecondaryUniformityThreshold]
	,ds.[SecondaryDisplayValue]
	,ds.[SecondaryDisplayResolution]
	,ds.[SecondaryIsDisplayEnabled]
	,ds.[SecondaryIsTargetValueEnabled]
	,ds.[SecondaryCalculationResolution]
	,ds.[CycleUid]
FROM ds
JOIN [dbo].[OrderDetailsItems] as oi ON ds.[OrderDetailsItemId] = oi.[OrderDetailsItemId]
WHERE (@ShowOnlyLatest = 0 OR ds.LatestCycle = 1)
ORDER BY ds.[CycleNumber] ASC  -- Bug #2 fix: ensure cycles are always returned in creation order

END
GO
