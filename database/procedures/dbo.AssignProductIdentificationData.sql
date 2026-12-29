-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.AssignProductIdentificationData                                                MBA-577
    ---------------------------------------------------------------------------------------------
    Saves the Identification page. This copy adds the three fields the sensor calibration wizard
    needs, which the front end was already sending and the procedure was rejecting:

        Tolerance                  "סטייה מותרת"   DECIMAL(18,6)
        Resolution                 "רזולוציה"      DECIMAL(18,6)
        SpecificationReferenceIds  reference docs  NVARCHAR(MAX), a CSV of ids

    Why a CSV and not a link table
    ------------------------------
    Reference Document became multi-select. The column that held it, SpecificationReferenceId, is
    a single INT and stays exactly as it was so anything still sending it keeps working. The new
    column follows MeasurementValueList on the same table - a comma-separated list in one NVARCHAR
    - because that is the pattern this table already uses and the one the front end is coded to.
    A proper link table would be tidier and is a separate change.

    The NULL convention, and the one place it breaks
    ------------------------------------------------
    Every parameter here means "leave it alone" when NULL. That works for Tolerance and Resolution.
    It does not work for a multi-select: deselecting every reference document has to be storable,
    and under COALESCE the last selection would be impossible to remove. So an empty string clears
    the column and NULL leaves it - the same shape DiagramMapLink already uses on the line above.

    Round-tripped on STAGE against a live item: write, clear-the-list, restore.

    MBA-855: a new UUT serial is also written to the device's sensor table rows that carry its
    MABA No or none, so page 1 and the table show the same serial. Rows carrying another MABA No
    are left alone. Tested by database/tests/Test-AssignProductIdentificationSerialSync.sql.

    MBA-802: a humidity device (secondary category "Humidity") has a second set of Guard Band,
    tolerance and resolution for its %RH readings. They go to HumidityAccuracy, HumidityTolerance
    and HumidityResolution (database/schema/dbo.OrderDetailsItems.Humidity.sql), typed like
    Accuracy, Tolerance and Resolution, which keep holding the temperature set. NULL leaves the
    column alone, like everywhere here.

    Unlike those, the three humidity parameters are text, so they can also be cleared: an empty
    string empties the column, the way SpecificationReferenceIds and DiagramMapLink do. As numeric
    parameters they could not be - N'' does not convert to a number and failed the whole save -
    so a cleared field came back on reload, and a device moved out of "Humidity" kept its values
    (review of app PR #160). Anything else is converted with TRY_CONVERT; a value that is not a
    number leaves the column as it is.

    MBA-980: OrderDetailsItems.ControllerType is dropped
    (database/schema/dbo.OrderDetailsItems.DropControllerType.sql). The controller belongs to a
    chamber cycle, not to the device: one chamber can use one controller for heating and another
    for cooling (Nofar, Jira 38264). It now lives in CalibrationCycles.ControllerTypeStatusId,
    ControllerManufacturer and ControllerModel, saved by dbo.SaveCalibrationCycleSettings. No screen
    ever filled the device-level field, and the app leaves out null parameters, so no caller sent it.

    MBA-800: a chamber can be calibrated for two measured values, Temperature + RH first
    (database/schema/dbo.OrderDetailsItems.SecondaryMeasuredValue.sql). @SecondaryMeasurementUnitId
    is the second value's unit and @SecondaryMeasurementValueList its set points; both text, NULL
    leaves the column, '' clears it, like the humidity parameters. The second value's Guard Band,
    tolerance and resolution are the @Humidity* parameters, so any second unit other than %RH is
    refused (51000) before anything is written - CO2 and pressure will get their own columns rather
    than be stored in Humidity*. A unit text that is not a number is refused too, not ignored: it
    would otherwise save the page without the pair the calibrator chose.

    @ControllerType is still accepted and ignored. The app's device-identification schema still
    has the field, and removing the parameter would turn any value it ever sent into a failed save
    of the whole page ("not a parameter for procedure"). Remove the parameter once the app no
    longer has controllerType (Kate, Jira 38267).

    MBA-1005: @ReportApproverId is the user who puts the second signature on the report
    (database/schema/dbo.OrderDetailsItems.ReportApproverId.sql). Calibrator 2 became a trainee who
    is "empty by default", so both @SecondCalibratorId and @ReportApproverId can now be cleared:
    0 empties the column, NULL leaves it, any other id sets it. Ids are identities starting at 1,
    so 0 never names a user.

    The approver is checked here as well as on the screen (review of PR #100), so a stale tab or a
    wrong caller cannot put someone else's name on the second signature. Refused (51000):
      - a new approver who does not exist, is inactive, or lacks Users.CanApproveReports;
      - Calibrator 1 as approver when the customer requires a second person (SignatureAmount = 2);
      - changing or clearing the approver once the report is signed (RemarksLockedDate set).
    Re-sending the stored approver is never refused, so a line backfilled from Calibrator 2 still
    saves before its approver has been given the authorization.

    MBA-1005: @ReportPageSettings is the Report screen's JSON of choices that have no column (Type,
    Conclusion type, Drawing/Graph/Drift/Colors; see schema/dbo.OrderDetailsItems.ReportPageSettings.sql),
    so the approver signs the report with Calibrator 1's choices. NULL leaves it; anything but a
    JSON object is refused. Changing them is refused, with the same rule and texts as
    dbo.SetReportDisplayOptions for "% of Spec" (review of PR #100): by the line's approver unless
    they are also its main calibrator, and once the report is signed. Re-sending the stored value,
    or a first value on a line that has none, is never refused; the app's approver session does not
    send it at all.

    MBA-1074: @CalibrationConclusion is the verdict of the report being generated, as Priority's
    conclusion code (99, 37, 38, 39, 40, 45; see schema/dbo.OrderDetailsItems.CalibrationConclusion.sql).
    NULL leaves it; any other value is refused (51000) before anything is written. The column is the
    latest GENERATED report's verdict, also after the calibrator's Send: a report the approver sends
    back is fixed and generated again, and its GR must carry the new verdict (review of PR #175,
    round 2). What was issued is not kept here but on the approver's H2 in dbo.PriorityStatusOutbox
    (see dbo.fnCalibrationConclusion); a cancelled correction puts the issued verdict back here
    (dbo.ResolveCustomerPortalRequest).

    MBA-1038: @ThermocoupleType is the customer's thermocouple type (T, S, R, K, J, E;
    database/schema/dbo.OrderDetailsItems.ThermocoupleType.sql). With one, the sensors table converts
    the sensor's mV reading to temperature with the type's ASTM E230 table. NULL leaves it, ''
    clears it; anything but an active type in dbo.ThermocoupleTypes is refused (51000) before
    anything is written, and so is any change of type once the report is signed (RemarksLockedDate),
    because the type decides which table the signed readings were converted with.

    MBA-1030: while the report is being reissued (an Open dbo.CalibrationReportRevision) a change to the
    thermocouple type, resolution, measurement unit, set points or calibration date - and the second
    measured value's resolution, unit or set points - is refused (55001,
    dbo.ThrowIfReportResultsLocked): the correction clears RemarksLockedDate, which would otherwise
    switch the MBA-1038 check off. Tolerance, serial number and expiry date may change.
*/
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 21/06/2025
-- Description:	Procedure enrich data for calibrated device in orders
-- JiraLink: 
-- =============================================
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE [dbo].[AssignProductIdentificationData]
@UserEmail NVARCHAR(50),
@OrderDetailId INT,
@OrderDetailsItemId INT = NULL,
@ActualCalibrationDate DATETIME2(0)= NULL,	
@NextCalibrationDate DATETIME2(0)= NULL,	
@SerialNumber NVARCHAR(100)= NULL,
@ManufacturerNumber	NVARCHAR(100)= NULL,
@DeviceModel NVARCHAR(100)= NULL,	
@AdditionalDeviceNumber NVARCHAR(100)= NULL,
@OrdersMainCategoryId INT= NULL,
@OrdersSecondaryCategoryId INT= NULL,
@OrdersDeviceManufacturer NVARCHAR(100) = NULL,
@OrdersProductTypeId INT= NULL,
@CalibrationSpecificationId INT= NULL,
@SpecificationReferenceId INT= NULL,
@MeasurementUnitId INT= NULL,
@MeasurementPoints INT= NULL,
@MeasurementValueList NVARCHAR(MAX) = NULL,
@OrderLineCnt_new INT = NULL,
@Accuracy TINYINT = NULL,
@MbaReportNumber NVARCHAR(100) =NULL,
@StickerAmount TINYINT = NULL,
@StickerTypeId INT = NULL,
@SecondCalibratorId INT = NULL,
@MainCalibratorId INT = NULL,
@ReportApproverId INT = NULL,	/* MBA-1005: 0 clears, NULL leaves (see the header) */
@Volume DECIMAL(16,4) = NULL,
@VisualCheck NVARCHAR(200) = NULL,
@ShouldShowGraphV BIT = NULL, 
@ShouldShowCertificateIcon BIT = NULL,
@ReportPageSettings NVARCHAR(1000) = NULL,	/* MBA-1005: JSON, NULL leaves it (see the header) */
@CalibrationConclusion VARCHAR(10) = NULL,	/* MBA-1074: Priority conclusion code, NULL leaves it (see the header). Wider than a code on purpose: '999' must fail, not become '99' */
@RequiredProbability TINYINT = NULL,
@ReportLanguage NVARCHAR(50) = NULL,
@SiteAddress NVARCHAR(100) = NULL,
@ProductLocation NVARCHAR(50) = NULL,
@ControllerType NVARCHAR(40) = NULL,	/* MBA-980: deprecated, accepted and ignored (see the header) */
@DiagramMapLink NVARCHAR(200) = NULL,
	/* MBA-577: sensor identification. Tolerance and Resolution are scalar.
	   SpecificationReferenceIds is a CSV because Reference Document became multi-select;
	   the older singular SpecificationReferenceId is left in place so anything still
	   sending it keeps working. */
	@Tolerance DECIMAL(18,6) = NULL,
	@Resolution DECIMAL(18,6) = NULL,
	@SpecificationReferenceIds NVARCHAR(MAX) = NULL,
	/* MBA-802: the humidity set of a humidity device; the temperature set stays in
	   @Accuracy, @Tolerance and @Resolution. Text, so '' can clear them (see the header). */
	@HumidityAccuracy NVARCHAR(50) = NULL,
	@HumidityTolerance NVARCHAR(50) = NULL,
	@HumidityResolution NVARCHAR(50) = NULL,
	/* MBA-800: the chamber's second measured value - its unit (an id; only %RH for now) and its
	   set points (CSV like @MeasurementValueList). Text, so '' clears them (see the header). */
	@SecondaryMeasurementUnitId NVARCHAR(50) = NULL,
	@SecondaryMeasurementValueList NVARCHAR(MAX) = NULL,
	/* MBA-1038: the thermocouple type's letter; NULL leaves it, '' clears it (see the header). */
	@ThermocoupleType NVARCHAR(10) = NULL
AS
BEGIN

	/* MBA-1038: checked before anything is written. */
	DECLARE @ThermocoupleText NVARCHAR(10) = UPPER(LTRIM(RTRIM(@ThermocoupleType)));
	IF NULLIF(@ThermocoupleText, N'') IS NOT NULL
	   AND NOT EXISTS (SELECT 1 FROM [dbo].[ThermocoupleTypes] WHERE Code = @ThermocoupleText AND IsActive = 1)
		THROW 51000, 'ThermocoupleType is not a supported thermocouple type (T, S, R, K, J, E).', 1;

	/* MBA-1038 (review of #124): the type decides which table the readings were converted with, so a
	   signed report's type is locked like its approver and options. '' and NULL both mean "none";
	   re-sending the stored type is never refused. */
	IF @ThermocoupleText IS NOT NULL
	   AND EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems]
	               WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId = @OrderDetailsItemId
	                 AND RemarksLockedDate IS NOT NULL
	                 AND ISNULL(ThermocoupleType, '') <> ISNULL(NULLIF(@ThermocoupleText, N''), ''))
		THROW 51000, 'The report is signed; its thermocouple type can no longer change.', 1;

	/* MBA-800: checked before anything is written. Only %RH, because the second value's Guard
	   Band, tolerance and resolution are the Humidity* columns - CO2 or pressure must not land
	   there. Looked up by name: unit ids are not guaranteed to match between servers. */
	DECLARE @SecondaryUnitText NVARCHAR(50) = LTRIM(RTRIM(@SecondaryMeasurementUnitId));
	DECLARE @SecondaryUnitId INT = TRY_CONVERT(INT, NULLIF(@SecondaryUnitText, N''));
	IF NULLIF(@SecondaryUnitText, N'') IS NOT NULL AND @SecondaryUnitId IS NULL
		THROW 51000, 'SecondaryMeasurementUnitId is not a unit id.', 1;
	IF @SecondaryUnitId IS NOT NULL
	   AND NOT EXISTS (SELECT 1 FROM [dbo].[MeasurementDeviceUnits]
	                   WHERE MeasurementDeviceUnitId = @SecondaryUnitId AND ShortNameEn = N'%RH' AND IsDeleted = 0)
		/* %% : THROW reads a lone % as a format code - '%RH' came back as an EMPTY message on STAGE */
		THROW 51000, 'The second measured value can only be %%RH for now (MBA-800: Temperature + RH).', 1;

	/* The set points belong to the unit (review of PR #62). A list is refused when the device would
	   end up with no second unit - this save clears it, or none is sent and none is stored - and
	   clearing the unit clears the list with it, so "temperature only" never keeps RH set points.
	   The cycles' RH settings are kept on purpose: the app neither shows nor saves them while the
	   device has no second unit, and switching the device back to Temperature + RH brings them back. */
	DECLARE @SecondaryListText NVARCHAR(MAX) = NULLIF(LTRIM(RTRIM(@SecondaryMeasurementValueList)), N'');
	IF @SecondaryListText IS NOT NULL
	   AND (   @SecondaryUnitText = N''
	        OR (    @SecondaryUnitId IS NULL
	            AND NOT EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems]
	                            WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId = @OrderDetailsItemId
	                              AND SecondaryMeasurementUnitId IS NOT NULL)))
		THROW 51000, 'SecondaryMeasurementValueList needs a second measured value (SecondaryMeasurementUnitId).', 1;
	IF @SecondaryUnitText = N''
		SET @SecondaryMeasurementValueList = N'';

	/* MBA-1030 (review of PR #134): opening a correction clears RemarksLockedDate, which also switched
	   the check above off. While the report is being reissued, what its results were calculated with -
	   thermocouple type, resolution, measurement unit, set points, the second measured value's
	   resolution, unit and set points - and its calibration date stay as issued (55001). Tolerance
	   (both), serial number and expiry date may change; re-sending a stored value is never refused.
	   NULL leaves a column (see the UPDATE below), so only a sent value is compared; the second value's
	   columns are compared with what the UPDATE would store ('' clears them). Placed after the second
	   value's checks, which set @SecondaryUnitText / @SecondaryUnitId. */
	IF EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision]
	           WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId = @OrderDetailsItemId AND Status = N'Open')
	   AND EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems] AS x
	               WHERE x.OrderDetailId = @OrderDetailId AND x.OrderDetailsItemId = @OrderDetailsItemId
	                 AND (   (@ThermocoupleText IS NOT NULL
	                          AND ISNULL(x.ThermocoupleType, '') <> ISNULL(NULLIF(@ThermocoupleText, N''), ''))
	                      OR (@Resolution IS NOT NULL AND ISNULL(x.Resolution, 0) <> @Resolution)
	                      OR (NULLIF(@MeasurementUnitId, 0) IS NOT NULL AND ISNULL(x.MeasurementUnitId, 0) <> @MeasurementUnitId)
	                      OR (@MeasurementValueList IS NOT NULL
	                          AND ISNULL(x.MeasurementValueList, N'') COLLATE Latin1_General_100_BIN2
	                              <> @MeasurementValueList COLLATE Latin1_General_100_BIN2)
	                      OR (@ActualCalibrationDate IS NOT NULL
	                          AND (x.ActualCalibrationDate IS NULL
	                               OR CAST(x.ActualCalibrationDate AS DATE) <> CAST(@ActualCalibrationDate AS DATE)))
	                      /* review of PR #134, round 2: the second measured value (RH) */
	                      OR (@HumidityResolution IS NOT NULL
	                          AND NOT EXISTS (SELECT x.HumidityResolution
	                                          INTERSECT
	                                          SELECT IIF(LTRIM(RTRIM(@HumidityResolution)) = N'', NULL,
	                                                     COALESCE(TRY_CONVERT(DECIMAL(18,6), @HumidityResolution),
	                                                              x.HumidityResolution))))
	                      OR (@SecondaryUnitText IS NOT NULL
	                          AND NOT EXISTS (SELECT x.SecondaryMeasurementUnitId
	                                          INTERSECT
	                                          SELECT IIF(@SecondaryUnitText = N'', NULL,
	                                                     COALESCE(@SecondaryUnitId, x.SecondaryMeasurementUnitId))))
	                      OR (@SecondaryMeasurementValueList IS NOT NULL
	                          AND NOT EXISTS (SELECT x.SecondaryMeasurementValueList COLLATE Latin1_General_100_BIN2
	                                          INTERSECT
	                                          SELECT IIF(LTRIM(RTRIM(@SecondaryMeasurementValueList)) = N'', NULL,
	                                                     LTRIM(RTRIM(@SecondaryMeasurementValueList)))
	                                                 COLLATE Latin1_General_100_BIN2))))
		EXEC [dbo].[ThrowIfReportResultsLocked] @OrderDetailsItemId = @OrderDetailsItemId;

	IF @ReportPageSettings IS NOT NULL AND ISJSON(@ReportPageSettings, OBJECT) <> 1
		THROW 51000, 'ReportPageSettings must be a JSON object.', 1;

	SET @CalibrationConclusion = NULLIF(LTRIM(RTRIM(@CalibrationConclusion)), '');
	IF @CalibrationConclusion IS NOT NULL AND @CalibrationConclusion NOT IN ('99', '37', '38', '39', '40', '45')
		THROW 51000, 'CalibrationConclusion must be one of 99, 37, 38, 39, 40, 45.', 1;

	IF @ReportPageSettings IS NOT NULL
	BEGIN
		DECLARE @PageSettingsUserId INT, @StoredPageSettings NVARCHAR(1000), @PageMainId INT,
		        @PageApproverId INT, @PageLockedDate DATETIME2(0);
		SELECT TOP (1) @PageSettingsUserId = ID FROM [dbo].[Users] WHERE Email = @UserEmail ORDER BY IsActive DESC, ID;
		SELECT @StoredPageSettings = ReportPageSettings, @PageMainId = MainCalibratorId,
		       @PageApproverId = ReportApproverId, @PageLockedDate = RemarksLockedDate
		FROM [dbo].[OrderDetailsItems]
		WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId = @OrderDetailsItemId;

		/* nothing stored yet (a line never generated from the MBA-1005 screen) has no choices to protect */
		IF @StoredPageSettings IS NOT NULL AND @StoredPageSettings <> @ReportPageSettings
		BEGIN
			IF @PageApproverId = @PageSettingsUserId AND (@PageMainId IS NULL OR @PageMainId <> @PageSettingsUserId)
				THROW 51000, 'The report approver cannot change the report options.', 1;
			IF @PageLockedDate IS NOT NULL
				THROW 51000, 'The report is signed; its options can no longer change.', 1;
		END
	END

	IF @ReportApproverId IS NOT NULL
	BEGIN
		DECLARE @StoredApproverId INT, @StoredMainId INT, @StoredLockedDate DATETIME2(0);
		SELECT @StoredApproverId = ReportApproverId, @StoredMainId = MainCalibratorId,
		       @StoredLockedDate = RemarksLockedDate
		FROM [dbo].[OrderDetailsItems]
		WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId = @OrderDetailsItemId;

		DECLARE @NewApproverId INT = NULLIF(@ReportApproverId, 0);
		DECLARE @IsApproverChanged BIT =
			CASE WHEN @NewApproverId IS NULL AND @StoredApproverId IS NULL THEN 0
			     WHEN @NewApproverId = @StoredApproverId THEN 0
			     ELSE 1 END;

		IF @IsApproverChanged = 1 AND @StoredLockedDate IS NOT NULL
			THROW 51000, 'The report is signed; its approver can no longer change.', 1;
		IF @IsApproverChanged = 1 AND @NewApproverId IS NOT NULL
		   AND NOT EXISTS (SELECT 1 FROM [dbo].[Users]
		                   WHERE ID = @NewApproverId AND IsActive = 1 AND CanApproveReports = 1)
			THROW 51000, 'The report approver must be an active user with the second-signature authorization.', 1;
		IF @NewApproverId = COALESCE(NULLIF(@MainCalibratorId, 0), @StoredMainId)
		   AND EXISTS (SELECT 1
		               FROM [dbo].[OrderDetails] AS od
		               JOIN [dbo].[OrderWorkPlans] AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
		               JOIN [dbo].[Customers] AS c ON c.CustomerId = wp.CustomerId
		               WHERE od.OrderDetailId = @OrderDetailId AND c.SignatureAmount = 2)
			THROW 51000, 'This customer requires a second person to approve the report.', 1;
	END

	DECLARE @OrderDetailItemIdInserted INT
	-- MBA-1025: Users.Email is not unique - take one row, the active one first
	DECLARE @UserId INT = (SELECT TOP (1) ID FROM [dbo].[Users] WHERE Email = @UserEmail ORDER BY IsActive DESC, ID);

	/*In some cases there are no information in order details and we need to insert it*/
	IF NOT EXISTS (SELECT 1 FROM [dbo].[OrderDetailsItems] WHERE OrderDetailId = @OrderDetailId AND OrderDetailsItemId =@OrderDetailsItemId )
		BEGIN
			INSERT INTO [dbo].[OrderDetailsItems]
					   ([OrderDetailId]
					   ,[ActualCalibrationDate]
					   ,[NextCalibrationDate]
					   ,[SerialNumber]
					   ,[ManufacturerNumber]
					   ,[DeviceModel]
					   ,[AdditionalDeviceNumber]
					   ,[CalibrationSpecificationId]
					   ,[SpecificationReferenceId]
					   ,[MeasurementUnitId]
					   ,[MeasurementPoints]
					   ,[MeasurementValueList]
					   ,[CreatedDate]
					   ,[CreatedByUserId]
					   ,[Accuracy]
					   ,[IsManuallyAdded]
					   ,[MbaReportNumber]
					   ,[StickerAmount]
					   ,[StickerTypeId]
					   ,[SecondCalibratorId]
					   ,[MainCalibratorId]
					   ,[ReportApproverId]
					   ,[Volume]
					   ,[VisualCheck]
					   ,[ShouldShowGraphV]
					   ,[ShouldShowCertificateIcon]
					   ,[ReportPageSettings]
					   ,[CalibrationConclusion]
					   ,[RequiredProbability]
					   ,[ReportLanguage]
					   ,[SiteAddress]
					   ,[ProductLocation]
					   ,[OrdersDeviceManufacturer] 
					   ,[DiagramMapLink]
					   ,[Tolerance]
					   ,[Resolution]
					   ,[SpecificationReferenceIds]
					   ,[HumidityAccuracy]
					   ,[HumidityTolerance]
					   ,[HumidityResolution]
					   ,[SecondaryMeasurementUnitId]
					   ,[SecondaryMeasurementValueList]
					   ,[ThermocoupleType]
					)
				 SELECT
					@OrderDetailId,	
					@ActualCalibrationDate,	
					@NextCalibrationDate,	
					@SerialNumber,
					@ManufacturerNumber,
					@DeviceModel,	
					@AdditionalDeviceNumber,
					@CalibrationSpecificationId,
					@SpecificationReferenceId,
					@MeasurementUnitId,
					@MeasurementPoints,
					@MeasurementValueList,
					SYSUTCDATETIME(),
					@UserId,
					@Accuracy,
					1,
					@MbaReportNumber,
					@StickerAmount,
					@StickerTypeId,
					NULLIF(@SecondCalibratorId, 0),
					@MainCalibratorId,
					NULLIF(@ReportApproverId, 0),
					@Volume,
					@VisualCheck,
					@ShouldShowGraphV,
					@ShouldShowCertificateIcon,
					@ReportPageSettings,
					@CalibrationConclusion,
					@RequiredProbability,
					@ReportLanguage,
					@SiteAddress,
					@ProductLocation,
					@OrdersDeviceManufacturer,
					@DiagramMapLink,
					@Tolerance,
					@Resolution,
					NULLIF(@SpecificationReferenceIds, ''),
					TRY_CONVERT(TINYINT, NULLIF(LTRIM(RTRIM(@HumidityAccuracy)), N'')),
					TRY_CONVERT(DECIMAL(18,6), NULLIF(LTRIM(RTRIM(@HumidityTolerance)), N'')),
					TRY_CONVERT(DECIMAL(18,6), NULLIF(LTRIM(RTRIM(@HumidityResolution)), N'')),
					@SecondaryUnitId,
					NULLIF(LTRIM(RTRIM(@SecondaryMeasurementValueList)), N''),
					NULLIF(@ThermocoupleText, N'')
				SELECT @OrderDetailItemIdInserted = SCOPE_IDENTITY()

		END

	UPDATE [dbo].[OrderDetails] 
	SET [OrdersProductTypeId] = IIF(@OrdersProductTypeId IS NULL,[OrdersProductTypeId], @OrdersProductTypeId)
		,[MainCategoryId] = IIF(@OrdersMainCategoryId IS NULL,[MainCategoryId], @OrdersMainCategoryId)
		,[SecondaryCategoryId] =IIF(@OrdersSecondaryCategoryId IS NULL,[SecondaryCategoryId],@OrdersSecondaryCategoryId)
	WHERE OrderDetailId = @OrderDetailId-- AND [OrdersProductTypeId] <> @OrdersProductTypeId

	UPDATE [dbo].[OrderDetails] 
	SET [OrderLineCnt] = IIF(@OrderLineCnt_new IS NULL,[OrderLineCnt], @OrderLineCnt_new)
	WHERE OrderDetailId = @OrderDetailId AND [OrderLineCnt] <> COALESCE(@OrderLineCnt_new,[OrderLineCnt])

	/* MBA-855: the device's MABA No before this save, so its table rows still match it below
	   even when this same save changes the MABA No. */
	DECLARE @ItemId INT = COALESCE(@OrderDetailsItemId,@OrderDetailItemIdInserted)
	DECLARE @MabaBefore NVARCHAR(100) = (SELECT LTRIM(RTRIM([MbaReportNumber])) FROM [dbo].[OrderDetailsItems] WHERE OrderDetailsItemId = @ItemId)

	UPDATE [dbo].[OrderDetailsItems]
			SET
			 [ActualCalibrationDate] = IIF(@ActualCalibrationDate IS NULL,[ActualCalibrationDate],@ActualCalibrationDate)
			,[NextCalibrationDate] = IIF(@NextCalibrationDate IS NULL,[NextCalibrationDate],@NextCalibrationDate)
			,[SerialNumber] = IIF(@SerialNumber IS NULL,[SerialNumber],@SerialNumber)
			,[ManufacturerNumber] = IIF(@ManufacturerNumber IS NULL,[ManufacturerNumber],@ManufacturerNumber)
			,[DeviceModel] = IIF(@DeviceModel IS NULL,[DeviceModel],@DeviceModel)
			,[AdditionalDeviceNumber] = IIF(@AdditionalDeviceNumber IS NULL,[AdditionalDeviceNumber],@AdditionalDeviceNumber)
			,[CalibrationSpecificationId] = IIF(@CalibrationSpecificationId IS NULL,[CalibrationSpecificationId],@CalibrationSpecificationId)
			,[SpecificationReferenceId] = IIF(@SpecificationReferenceId IS NULL,[SpecificationReferenceId],@SpecificationReferenceId)
			,[MeasurementUnitId] = IIF(@MeasurementUnitId IS NULL,[MeasurementUnitId],@MeasurementUnitId)
			,[MeasurementPoints] = IIF(@MeasurementPoints IS NULL,[MeasurementPoints],@MeasurementPoints)
			,[MeasurementValueList] = IIF(@MeasurementValueList IS NULL,[MeasurementValueList],@MeasurementValueList)
			,[UpdatedDate] = SYSUTCDATETIME()
			,[UpdateUserID] = @UserId
			,[Accuracy] = IIF(@Accuracy IS NULL,[Accuracy],@Accuracy)
			,[MbaReportNumber] = IIF(@MbaReportNumber IS NULL,[MbaReportNumber],@MbaReportNumber)
			,[StickerAmount] = IIF(@StickerAmount IS NULL,[StickerAmount],@StickerAmount)
			,[StickerTypeId] = IIF(@StickerTypeId IS NULL,[StickerTypeId],@StickerTypeId)
			/* MBA-1005: 0 clears Calibrator 2 and the approver, NULL leaves them (see the header). */
			,[SecondCalibratorId] = IIF(@SecondCalibratorId = 0, NULL, COALESCE(@SecondCalibratorId,[SecondCalibratorId]))
			,[ReportApproverId] = IIF(@ReportApproverId = 0, NULL, COALESCE(@ReportApproverId,[ReportApproverId]))
			,[MainCalibratorId] = COALESCE(@MainCalibratorId,[MainCalibratorId])
			,[Volume] = COALESCE(@Volume,[Volume])
			,[VisualCheck] = COALESCE(@VisualCheck,[VisualCheck])
			,[ShouldShowGraphV] = COALESCE(@ShouldShowGraphV,[ShouldShowGraphV])
			,[ShouldShowCertificateIcon] = COALESCE(@ShouldShowCertificateIcon,[ShouldShowCertificateIcon])
			,[ReportPageSettings] = COALESCE(@ReportPageSettings,[ReportPageSettings])
			/* MBA-1074: the latest generated report's verdict (see the header) */
			,[CalibrationConclusion] = COALESCE(@CalibrationConclusion,[CalibrationConclusion])
			,[RequiredProbability] = COALESCE(@RequiredProbability,[RequiredProbability])
			,[ReportLanguage] = COALESCE(@ReportLanguage,[ReportLanguage])
			,[SiteAddress] = COALESCE(@SiteAddress,[SiteAddress])
			,[ProductLocation] = COALESCE(@ProductLocation,[ProductLocation])
			,[OrdersDeviceManufacturer] = COALESCE(@OrdersDeviceManufacturer,[OrdersDeviceManufacturer])
			,[DiagramMapLink] = IIF(@DiagramMapLink ='',NULL,COALESCE(@DiagramMapLink,[DiagramMapLink]))
			,[Tolerance] = COALESCE(@Tolerance,[Tolerance])
			,[Resolution] = COALESCE(@Resolution,[Resolution])
			/* '' clears the selection, NULL leaves it alone. Deselecting every reference
			   document has to be storable, and COALESCE on its own would make that
			   impossible. Same shape as DiagramMapLink above. */
			,[SpecificationReferenceIds] = IIF(@SpecificationReferenceIds = '',NULL,COALESCE(@SpecificationReferenceIds,[SpecificationReferenceIds]))
			/* MBA-802: NULL leaves it, '' clears it, a number sets it, anything else leaves it. */
			,[HumidityAccuracy] = IIF(LTRIM(RTRIM(@HumidityAccuracy)) = N'', NULL,
			                          COALESCE(TRY_CONVERT(TINYINT, @HumidityAccuracy), [HumidityAccuracy]))
			,[HumidityTolerance] = IIF(LTRIM(RTRIM(@HumidityTolerance)) = N'', NULL,
			                           COALESCE(TRY_CONVERT(DECIMAL(18,6), @HumidityTolerance), [HumidityTolerance]))
			,[HumidityResolution] = IIF(LTRIM(RTRIM(@HumidityResolution)) = N'', NULL,
			                            COALESCE(TRY_CONVERT(DECIMAL(18,6), @HumidityResolution), [HumidityResolution]))
			/* MBA-800: NULL leaves it, '' clears it (back to a temperature-only chamber); the unit
			   was validated at the top. */
			,[SecondaryMeasurementUnitId] = IIF(@SecondaryUnitText = N'', NULL,
			                                    COALESCE(@SecondaryUnitId, [SecondaryMeasurementUnitId]))
			,[SecondaryMeasurementValueList] = IIF(LTRIM(RTRIM(@SecondaryMeasurementValueList)) = N'', NULL,
			                                       COALESCE(LTRIM(RTRIM(@SecondaryMeasurementValueList)), [SecondaryMeasurementValueList]))
			/* MBA-1038: NULL leaves it, '' clears it; the type was validated at the top. */
			,[ThermocoupleType] = IIF(@ThermocoupleText = N'', NULL,
			                          COALESCE(@ThermocoupleText, [ThermocoupleType]))
	WHERE [OrderDetailId] = @OrderDetailId AND OrderDetailsItemId = COALESCE(@OrderDetailsItemId,@OrderDetailItemIdInserted)

	/* MBA-855: one UUT serial per MABA No. A new serial on the device also goes to its sensor
	   table rows that carry the device's MABA No (before or after this save) or none; rows
	   carrying another MABA No belong to another device and keep their own serial. Without
	   this, page 1 changed only the device and the table kept showing the old serial.
	   The comparison is binary, so a change of letter case alone still reaches the rows. */
	IF @SerialNumber IS NOT NULL
		UPDATE p
		SET  p.[SerialNumber] = @SerialNumber
			,p.[UpdatedDate]  = SYSUTCDATETIME()
			,p.[UpdateUserID] = @UserId
		FROM [dbo].[MeasurmentPointsToOrderDetailsItems] p
		JOIN [dbo].[OrderDetailsItems] i ON i.OrderDetailsItemId = p.OrderDetailsItemId
		WHERE p.OrderDetailsItemId = @ItemId
		  AND p.IsDeleted = 0
		  AND (   NULLIF(LTRIM(RTRIM(p.[MbaReportNumber])), '') IS NULL
		       OR NULLIF(LTRIM(RTRIM(i.[MbaReportNumber])), '') IS NULL
		       OR LTRIM(RTRIM(p.[MbaReportNumber])) = LTRIM(RTRIM(i.[MbaReportNumber]))
		       OR LTRIM(RTRIM(p.[MbaReportNumber])) = @MabaBefore)
		  AND ISNULL(p.[SerialNumber], N'') COLLATE Latin1_General_BIN2 <> @SerialNumber COLLATE Latin1_General_BIN2

	SELECT COALESCE(@OrderDetailsItemId,@OrderDetailItemIdInserted) as OrderDetailsItemId
END
