/*
    Tests for report revisions (the u1, u2 ... of a report)                             MBA-1030
        dbo.CalibrationReportRevision as opened by dbo.DecideReportUpdateRequest and cancelled by
        dbo.ResolveCustomerPortalRequest, dbo.fnReportNumberWithUpdate, dbo.GetReportRevision, and
        the results lock (dbo.ThrowIfReportResultsLocked) in the result writers.
    ---------------------------------------------------------------------------------------------
    Run with sqlcmd (sqlcmd -I -f 65001 -i ...): several procedures under test return result sets
    of their own, and a client that keeps only the first one shows nothing.
    Run against a database with the MBA-1030 objects deployed and
    data/Seed-ReportUpdateNotificationType.sql applied. Anything other than 'PASS' in Result is a
    failure; 'SKIP' says which fixture the database lacks.

    Every case runs in its own transaction and is rolled back (the last case checks). Fixtures are
    picked from the data, never hard-coded.

        @Decider     an active OperationManager / TeamLeader / SuperAdmin
        @Item        a live report with an active calibrator, @Od its OrderDetailId
        @CycleItem   a live report with a live calibration cycle (@CycleStart)
        @PointItem   a live report with live measuring points
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(100),
                    Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(80));

DROP TABLE IF EXISTS #D;
CREATE TABLE #D (id BIGINT, status NVARCHAR(20), updateCause NVARCHAR(20), isBillable BIT, notifiedCalibratorCount INT);
DROP TABLE IF EXISTS #Res;
CREATE TABLE #Res (customerPortalRequestId BIGINT, status NVARCHAR(20));
DROP TABLE IF EXISTS #Rev;
CREATE TABLE #Rev (id INT, orderDetailId INT, orderDetailsItemId INT, updateLevel INT, status NVARCHAR(20),
                   baseReportNumber NVARCHAR(100), reportNumber NVARCHAR(110), reason NVARCHAR(1000),
                   updateCause NVARCHAR(20), calibratorId INT, calibratorName NVARCHAR(400),
                   customerPortalRequestId BIGINT, calibrationDate DATETIME2(0), openedDate DATETIME2(3),
                   lastIssuedLevel INT);
DROP TABLE IF EXISTS #Sink;
CREATE TABLE #Sink (c1 SQL_VARIANT NULL);

/* ---------------------------------------------------------------------------------------------
   Fixtures
   --------------------------------------------------------------------------------------------- */
DECLARE @Decider NVARCHAR(100), @DeciderId INT, @Item INT, @Od INT, @Cust INT, @Base NVARCHAR(100),
        @CycleItem INT, @CycleOd INT, @CycleStart DATETIME2(0), @PointItem INT, @PointOd INT;

SELECT TOP (1) @Decider = LOWER(LTRIM(RTRIM(u.Email))), @DeciderId = u.ID
FROM dbo.Users AS u INNER JOIN dbo.UserRoles AS r ON r.UserRoleId = u.UserRoleId
WHERE u.IsActive = 1 AND r.UserRoleName IN (N'OperationManager', N'TeamLeader', N'SuperAdmin') AND u.Email LIKE N'%_@_%'
ORDER BY u.ID;

SELECT TOP (1) @Item = it.OrderDetailsItemId, @Od = it.OrderDetailId, @Cust = wp.CustomerId,
       @Base = NULLIF(it.MbaReportNumber, N'')
FROM dbo.OrderDetailsItems AS it
INNER JOIN dbo.OrderDetails   AS od ON od.OrderDetailId = it.OrderDetailId AND ISNULL(od.IsDeleted, 0) = 0
INNER JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
INNER JOIN dbo.Users          AS u  ON u.ID = it.MainCalibratorId AND u.IsActive = 1
WHERE ISNULL(it.IsDeleted, 0) = 0 AND NULLIF(it.MbaReportNumber, N'') IS NOT NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv WHERE rv.OrderDetailsItemId = it.OrderDetailsItemId)
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportFile AS f WHERE f.OrderDetailsItemId = it.OrderDetailsItemId)
ORDER BY it.OrderDetailsItemId DESC;

SELECT TOP (1) @CycleItem = c.OrderDetailsItemId, @CycleStart = c.CalibrationCycleStartDate, @CycleOd = it.OrderDetailId
FROM dbo.CalibrationCycles AS c
INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailsItemId = c.OrderDetailsItemId AND ISNULL(it.IsDeleted, 0) = 0
WHERE c.IsDeleted = 0
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv WHERE rv.OrderDetailsItemId = c.OrderDetailsItemId AND rv.Status = N'Open')
ORDER BY c.CalibrationCycleStartDate DESC;

SELECT TOP (1) @PointItem = p.OrderDetailsItemId, @PointOd = it.OrderDetailId
FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
INNER JOIN dbo.OrderDetailsItems AS it ON it.OrderDetailsItemId = p.OrderDetailsItemId AND ISNULL(it.IsDeleted, 0) = 0
WHERE p.IsDeleted = 0 AND p.ChannelNumber IS NOT NULL AND p.MeasuredValue IS NOT NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS d WHERE d.OrderDetailsItemId = it.OrderDetailsItemId) = 1
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv WHERE rv.OrderDetailsItemId = p.OrderDetailsItemId AND rv.Status = N'Open')
ORDER BY p.MeasurmentPointsToOrderDetailsItemId DESC;

INSERT @Out SELECT N'0 fixtures', N'decider and a report with an active calibrator', N'found',
       IIF(@Decider IS NULL OR @Item IS NULL, N'missing', N'found'),
       IIF(@Decider IS NULL OR @Item IS NULL, N'FAIL - sections 2-3 cannot run', N'PASS');

DECLARE @Req BIGINT, @Req2 BIGINT, @Err INT, @N INT, @S NVARCHAR(200), @Json NVARCHAR(MAX);

/* =============================================================================================
   Section 1 - dbo.fnReportNumberWithUpdate
   ============================================================================================= */
SET @S = CONCAT(dbo.fnReportNumberWithUpdate(N'2611011/72', 1), N'|', dbo.fnReportNumberWithUpdate(N'2611011/72', 0),
                N'|', dbo.fnReportNumberWithUpdate(N'2611011/72', 12), N'|', ISNULL(dbo.fnReportNumberWithUpdate(NULL, 1), N'null'));
INSERT @Out SELECT N'1 number', N'1a u1, original, u12, no number', N'2611011/72u1|2611011/72|2611011/72u12|null', @S,
       IIF(@S = N'2611011/72u1|2611011/72|2611011/72u12|null', N'PASS', N'FAIL');

/* =============================================================================================
   Section 2 - the decision opens the revision
   ============================================================================================= */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET RemarksLockedDate = '2026-12-01 10:00:00'
    WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;

    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber)
    VALUES (@Req, @Item, @Base);

    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Lab';

    TRUNCATE TABLE #Rev;
    INSERT #Rev EXEC dbo.GetReportRevision @LoggedInUserEmail = @Decider, @OrderDetailsItemId = @Item;
    SELECT @S = CONCAT(COUNT(*), N'/', MAX(updateLevel), N'/', MAX(status), N'/',
                       IIF(MAX(reportNumber) = CONCAT(@Base, N'u1'), N'number', N'?'), N'/', MAX(reason))
    FROM #Rev;
    INSERT @Out SELECT N'2 open', N'2a one Open revision, level 1, number base+u1, the reason', N'1/1/Open/number/MBA1030T wrong expiry date',
           @S, IIF(@S = N'1/1/Open/number/MBA1030T wrong expiry date', N'PASS', N'FAIL');

    SELECT @S = CONCAT(IIF(rv.BeforeRemarksLockedDate = '2026-12-01 10:00:00', N'snapshot', N'?'), N'/',
                       IIF(x.RemarksLockedDate IS NULL, N'unlocked', N'locked'), N'/',
                       IIF(rv.BeforeSerialNumber = x.SerialNumber OR (rv.BeforeSerialNumber IS NULL AND x.SerialNumber IS NULL), N'serial', N'?'))
    FROM dbo.CalibrationReportRevision AS rv
    INNER JOIN dbo.OrderDetailsItems AS x ON x.OrderDetailId = rv.OrderDetailId AND x.OrderDetailsItemId = rv.OrderDetailsItemId
    WHERE rv.CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'2 open', N'2a snapshot kept, remarks unlocked', N'snapshot/unlocked/serial', @S,
           IIF(@S = N'snapshot/unlocked/serial', N'PASS', N'FAIL');

    /* a second request for the same report while the first is open */
    SET @Err = NULL;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req2 = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req2, @Item, @Base);
    SAVE TRANSACTION BeforeSecond;
    BEGIN TRY
        EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req2, @UpdateCause = N'Lab';
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
    END CATCH;
    INSERT @Out SELECT N'2 open', N'2b a report already being updated is refused', N'52042', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 52042, N'PASS', N'FAIL');
    IF @@TRANCOUNT > 0 ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 open', N'2a decision opens the revision', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 2c the level continues after the archive's u-levels */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportFile (OrderDetailsItemId, MbaReportNumber, SourceKind, Variant, UpdateLevel,
                                      CoversFrom, CoversTo, StorageKey)
    VALUES (@Item, ISNULL(@Base, N'x'), 2, N'', 2, 1, 1, N'mba1030t/archive-u2.pdf');
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req, @Item, @Base);
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Customer';
    SELECT @N = UpdateLevel FROM dbo.CalibrationReportRevision WHERE CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'2 open', N'2c after archived u2 the next update is u3', N'3', CAST(@N AS NVARCHAR(10)),
           IIF(@N = 3, N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 open', N'2c level after the archive', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 2d rejecting the decided request cancels the revision and puts the lock back - and the issued
   verdict (MBA-1074: a PDF generated during the correction saved 37 over the issued 99) */
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET RemarksLockedDate = '2026-12-01 10:00:00', CalibrationConclusion = '99'
    WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req, @Item, @Base);
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Lab';
    UPDATE dbo.OrderDetailsItems SET CalibrationConclusion = '37'
    WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'MBA1030T not our mistake after all';
    SELECT @S = CONCAT(rv.Status, N'/', IIF(x.RemarksLockedDate = '2026-12-01 10:00:00', N'relocked', N'?'), N'/',
                       IIF(rv.ClosedDate IS NOT NULL, N'closed', N'?'), N'/', x.CalibrationConclusion)
    FROM dbo.CalibrationReportRevision AS rv
    INNER JOIN dbo.OrderDetailsItems AS x ON x.OrderDetailId = rv.OrderDetailId AND x.OrderDetailsItemId = rv.OrderDetailsItemId
    WHERE rv.CustomerPortalRequestId = @Req;
    INSERT @Out SELECT N'2 open', N'2d reject: revision Cancelled, lock and verdict restored', N'Cancelled/relocked/closed/99', @S,
           IIF(@S = N'Cancelled/relocked/closed/99', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'2 open', N'2d reject', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* =============================================================================================
   Section 3 - the results lock. A revision row is inserted directly: the decision is section 2.
   ============================================================================================= */
IF @CycleItem IS NULL
    INSERT @Out SELECT N'3 cycles', N'cycle writers', N'-', N'-', N'SKIP - no live calibration cycle';
ELSE
BEGIN
    DECLARE @EndDate DATETIME2(0), @StatusId INT, @Name NVARCHAR(200), @Unit INT, @Tested DECIMAL(18,6),
            @Spec NVARCHAR(100), @NameStatus INT, @TolV DECIMAL(18,6), @TolS DECIMAL(18,6), @TolE DECIMAL(18,6),
            @Res DECIMAL(18,6), @Unc DECIMAL(18,6), @Stab DECIMAL(18,6), @Unif DECIMAL(18,6), @DispV DECIMAL(18,6),
            @DispR DECIMAL(18,6), @DispOn BIT, @TargetOn BIT, @Ctrl INT, @CtrlM NVARCHAR(100), @CtrlMod NVARCHAR(100),
            @CalcRes DECIMAL(18,6);
    SELECT @EndDate = CalibrationCycleEndDate, @StatusId = CalibrationCycleStatusId, @Name = CalibrationCycleName,
           @Unit = UnitId, @Tested = TestedValue, @Spec = SpecificationReferenceIds, @NameStatus = CalibrationCycleNameStatusId,
           @TolV = ToleranceValue, @TolS = ToleranceStart, @TolE = ToleranceEnd, @Res = Resolution, @Unc = Uncertainty,
           @Stab = StabilityThreshold, @Unif = UniformityThreshold, @DispV = DisplayValue, @DispR = DisplayResolution,
           @DispOn = IsDisplayEnabled, @TargetOn = IsTargetValueEnabled, @Ctrl = ControllerTypeStatusId,
           @CtrlM = ControllerManufacturer, @CtrlMod = ControllerModel, @CalcRes = CalculationResolution
    FROM dbo.CalibrationCycles
    WHERE OrderDetailsItemId = @CycleItem AND CalibrationCycleStartDate = @CycleStart AND IsDeleted = 0;

    DECLARE @NewStart DATETIME2(0) = DATEADD(MINUTE, 1, ISNULL(@EndDate, @CycleStart));
    DECLARE @NewTolS DECIMAL(18,6) = ISNULL(@TolS, 0) - 0.5, @NewTolE DECIMAL(18,6) = ISNULL(@TolE, 0) + 0.5;
    DECLARE @NewRes DECIMAL(18,6) = ISNULL(@Res, 0) + 1;

    /* 3a the autosave's unchanged re-save of the live cycle passes */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@CycleOd, @CycleItem, 1, @DeciderId, @DeciderId);
        DELETE #Sink;
        INSERT #Sink EXEC dbo.AddCalibrationCycle @UserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @CycleStart, @CalibrationCycleEndDate = @EndDate, @CalibrationCycleName = @Name,
            @UnitId = @Unit, @TestedValue = @Tested, @SpecificationReferenceIds = @Spec,
            @CalibrationCycleStatusId = @StatusId, @CalibrationCycleNameStatusId = @NameStatus;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3a unchanged re-save of a live cycle passes', N'no error',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL');

    /* 3b a new cycle is refused */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@CycleOd, @CycleItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.AddCalibrationCycle @UserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @NewStart, @CalibrationCycleEndDate = NULL, @CalibrationCycleName = @Name,
            @UnitId = @Unit, @TestedValue = @Tested, @SpecificationReferenceIds = @Spec;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3b a new cycle is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');

    /* 3c deleting a cycle is refused */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@CycleOd, @CycleItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @CycleStart;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3c deleting a cycle is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');

    /* 3d tolerance alone may change; 3e resolution may not */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@CycleOd, @CycleItem, 1, @DeciderId, @DeciderId);
        DELETE #Sink;
        EXEC dbo.SaveCalibrationCycleSettings @UserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @CycleStart, @ToleranceValue = @TolV, @ToleranceStart = @NewTolS,
            @ToleranceEnd = @NewTolE, @Resolution = @Res, @Uncertainty = @Unc, @StabilityThreshold = @Stab,
            @UniformityThreshold = @Unif, @DisplayValue = @DispV, @DisplayResolution = @DispR,
            @IsDisplayEnabled = @DispOn, @IsTargetValueEnabled = @TargetOn, @ControllerTypeStatusId = @Ctrl,
            @ControllerManufacturer = @CtrlM, @ControllerModel = @CtrlMod, @CalculationResolution = @CalcRes, @Apply = 1;
        SELECT @S = CONCAT(ToleranceStart, N'..', ToleranceEnd) FROM dbo.CalibrationCycles
        WHERE OrderDetailsItemId = @CycleItem AND CalibrationCycleStartDate = @CycleStart AND IsDeleted = 0;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3d a new tolerance is saved', CONCAT(@NewTolS, N'..', @NewTolE),
           ISNULL(CAST(@Err AS NVARCHAR(10)), @S), IIF(@Err IS NULL AND @S = CONCAT(@NewTolS, N'..', @NewTolE), N'PASS', N'FAIL');

    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@CycleOd, @CycleItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.SaveCalibrationCycleSettings @UserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @CycleStart, @ToleranceValue = @TolV, @ToleranceStart = @TolS,
            @ToleranceEnd = @TolE, @Resolution = @NewRes, @Uncertainty = @Unc, @StabilityThreshold = @Stab,
            @UniformityThreshold = @Unif, @DisplayValue = @DispV, @DisplayResolution = @DispR,
            @IsDisplayEnabled = @DispOn, @IsTargetValueEnabled = @TargetOn, @ControllerTypeStatusId = @Ctrl,
            @ControllerManufacturer = @CtrlM, @ControllerModel = @CtrlMod, @CalculationResolution = @CalcRes, @Apply = 1;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3e a new resolution is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');

    /* 3f without an open revision the same change goes through (no regression) */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.SaveCalibrationCycleSettings @UserEmail = @Decider, @OrderDetailsItemId = @CycleItem,
            @CalibrationCycleStartDate = @CycleStart, @ToleranceValue = @TolV, @ToleranceStart = @TolS,
            @ToleranceEnd = @TolE, @Resolution = @NewRes, @Uncertainty = @Unc, @StabilityThreshold = @Stab,
            @UniformityThreshold = @Unif, @DisplayValue = @DispV, @DisplayResolution = @DispR,
            @IsDisplayEnabled = @DispOn, @IsTargetValueEnabled = @TargetOn, @ControllerTypeStatusId = @Ctrl,
            @ControllerManufacturer = @CtrlM, @ControllerModel = @CtrlMod, @CalculationResolution = @CalcRes, @Apply = 1;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'3 cycles', N'3f no revision: resolution change still saved', N'no error',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL');
END;

IF @PointItem IS NULL
    INSERT @Out SELECT N'4 points', N'point writer', N'-', N'-', N'SKIP - no live measuring points';
ELSE
BEGIN
    /* The device's points as the sensors table sends them (every row), with a new tolerance */
    DECLARE @Same NVARCHAR(MAX), @Changed NVARCHAR(MAX);
    SET @Same = (SELECT @PointItem AS OrderDetailsItemId,
                        JSON_QUERY((SELECT p.MeasurmentPointsToOrderDetailsItemId, p.MeasurmentPointName,
                                           p.MeasurmentPointCoordX, p.MeasurmentPointCoordY, p.SensorMeasurementDeviceId,
                                           p.ChannelNumber, p.MasterValue, p.MasterValueUnitId, p.AdditionalValue,
                                           p.AdditionalValueUnitId, p.StabilityValue, p.UncertancyValue, p.MeasuredValue,
                                           p.MeasuredValueUnitId, p.SerialNumber, p.MbaReportNumber,
                                           ISNULL(p.Tolerance, 0) + 1 AS Tolerance, p.NominalValue,
                                           CAST(p.PairId AS NVARCHAR(50)) AS PairId
                                    FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                                    WHERE p.OrderDetailsItemId = @PointItem AND p.IsDeleted = 0
                                    FOR JSON PATH, INCLUDE_NULL_VALUES)) AS Points
                 FOR JSON PATH, INCLUDE_NULL_VALUES);
    SET @Changed = (SELECT @PointItem AS OrderDetailsItemId,
                        JSON_QUERY((SELECT p.MeasurmentPointsToOrderDetailsItemId, p.MeasurmentPointName,
                                           p.MeasurmentPointCoordX, p.MeasurmentPointCoordY, p.SensorMeasurementDeviceId,
                                           p.ChannelNumber, p.MasterValue, p.MasterValueUnitId, p.AdditionalValue,
                                           p.AdditionalValueUnitId, p.StabilityValue, p.UncertancyValue,
                                           p.MeasuredValue + 0.5 AS MeasuredValue,
                                           p.MeasuredValueUnitId, p.SerialNumber, p.MbaReportNumber, p.Tolerance, p.NominalValue,
                                           CAST(p.PairId AS NVARCHAR(50)) AS PairId
                                    FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                                    WHERE p.OrderDetailsItemId = @PointItem AND p.IsDeleted = 0
                                    FOR JSON PATH, INCLUDE_NULL_VALUES)) AS Points
                 FOR JSON PATH, INCLUDE_NULL_VALUES);

    /* 4a the same readings with a new tolerance pass */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@PointOd, @PointItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @Decider, @Data = @Same;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        SET @S = LEFT(ERROR_MESSAGE(), 150);
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 points', N'4a same readings, new tolerance: saved', N'no error',
           IIF(@Err IS NULL, N'no error', CONCAT(@Err, N' ', @S)), IIF(@Err IS NULL, N'PASS', N'FAIL');

    /* 4b a changed reading is refused */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@PointOd, @PointItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @Decider, @Data = @Changed;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 points', N'4b a changed reading is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');

    /* 4c without a revision the changed reading is saved (no regression) */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @Decider, @Data = @Changed;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'4 points', N'4c no revision: changed reading saved', N'no error',
           ISNULL(CAST(@Err AS NVARCHAR(10)), N'no error'), IIF(@Err IS NULL, N'PASS', N'FAIL');
END;

/* =============================================================================================
   Section 5 - review of PR #134
   ============================================================================================= */

/* 5a decided, rejected, decided again: the cancelled u1 gives its level back */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req, @Item, @Base);
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Lab';
    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Cancelled';
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req2 = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req2, @Item, @Base);
    TRUNCATE TABLE #D;
    INSERT #D EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req2, @UpdateCause = N'Lab';
    SELECT @S = CONCAT(MAX(Status), N'/', MAX(UpdateLevel)) FROM dbo.CalibrationReportRevision WHERE CustomerPortalRequestId = @Req2;
    INSERT @Out SELECT N'5 review', N'5a decide, cancel, decide again: a new Open u1', N'Open/1', @S,
           IIF(@S = N'Open/1', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'5 review', N'5a decide again after a cancel', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 5b rejecting puts back what the calibrator corrected: serial, tolerance, each cycle's tolerance */
IF @CycleItem IS NULL
    INSERT @Out SELECT N'5 review', N'5b reject restores the report', N'-', N'-', N'SKIP - no live calibration cycle';
ELSE
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @CycleItem, N'MBA1030T wrong tolerance');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CustomerPortalRequestId, CalibratorId,
                                          OpenedByUserId, BeforeSerialNumber, BeforeNextCalibrationDate,
                                          BeforeActualCalibrationDate, BeforeTolerance, BeforeHumidityTolerance,
                                          BeforeCalibrationStatusId, BeforeRemarksLockedDate, BeforeCycleTolerances)
    SELECT x.OrderDetailId, x.OrderDetailsItemId, 1, @Req, @DeciderId, @DeciderId, x.SerialNumber, x.NextCalibrationDate,
           x.ActualCalibrationDate, x.Tolerance, x.HumidityTolerance, x.CalibrationStatusId, x.RemarksLockedDate,
           (SELECT c.CycleUid AS cycleUid, c.ToleranceValue AS toleranceValue, c.ToleranceStart AS toleranceStart,
                   c.ToleranceEnd AS toleranceEnd, c.SecondaryToleranceValue AS secondaryToleranceValue,
                   c.SecondaryToleranceStart AS secondaryToleranceStart, c.SecondaryToleranceEnd AS secondaryToleranceEnd
            FROM dbo.CalibrationCycles AS c WHERE c.OrderDetailsItemId = x.OrderDetailsItemId AND c.IsDeleted = 0
            FOR JSON PATH, INCLUDE_NULL_VALUES)
    FROM dbo.OrderDetailsItems AS x WHERE x.OrderDetailId = @CycleOd AND x.OrderDetailsItemId = @CycleItem;

    DECLARE @SerialBefore NVARCHAR(50), @TolBefore DECIMAL(18,6), @CycleTolBefore DECIMAL(18,6);
    SELECT @SerialBefore = SerialNumber, @TolBefore = Tolerance FROM dbo.OrderDetailsItems
    WHERE OrderDetailId = @CycleOd AND OrderDetailsItemId = @CycleItem;
    SELECT @CycleTolBefore = ToleranceStart FROM dbo.CalibrationCycles
    WHERE OrderDetailsItemId = @CycleItem AND CalibrationCycleStartDate = @CycleStart AND IsDeleted = 0;

    UPDATE dbo.OrderDetailsItems SET SerialNumber = N'MBA1030T-SN', Tolerance = ISNULL(Tolerance, 0) + 1
    WHERE OrderDetailId = @CycleOd AND OrderDetailsItemId = @CycleItem;
    UPDATE dbo.CalibrationCycles SET ToleranceStart = ISNULL(ToleranceStart, 0) - 0.25
    WHERE OrderDetailsItemId = @CycleItem AND CalibrationCycleStartDate = @CycleStart AND IsDeleted = 0;

    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'MBA1030T not our mistake';

    SELECT @S = CONCAT(IIF(EXISTS (SELECT 1 FROM dbo.OrderDetailsItems
                                   WHERE OrderDetailId = @CycleOd AND OrderDetailsItemId = @CycleItem
                                     AND ISNULL(SerialNumber, N'') = ISNULL(@SerialBefore, N'')
                                     AND ISNULL(Tolerance, -1) = ISNULL(@TolBefore, -1)), N'report', N'?'), N'/',
                       IIF(EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                                   WHERE OrderDetailsItemId = @CycleItem AND CalibrationCycleStartDate = @CycleStart
                                     AND IsDeleted = 0 AND ISNULL(ToleranceStart, -1) = ISNULL(@CycleTolBefore, -1)), N'cycle', N'?'));
    INSERT @Out SELECT N'5 review', N'5b reject restores serial, tolerance and cycle tolerance', N'report/cycle', @S,
           IIF(@S = N'report/cycle', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'5 review', N'5b reject restores the report', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 5c a report without a calibration date cannot be reissued */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    UPDATE dbo.OrderDetailsItems SET ActualCalibrationDate = NULL WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @Item, N'MBA1030T wrong expiry date');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CustomerPortalRequestItem (CustomerPortalRequestId, OrderDetailsItemId, MbaReportNumber) VALUES (@Req, @Item, @Base);
    EXEC dbo.DecideReportUpdateRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req, @UpdateCause = N'Lab';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5c no calibration date: refused', N'52045', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 52045, N'PASS', N'FAIL');

/* 5d identification: the calibration date stays, the serial number may change */
DECLARE @CalDate DATETIME2(0) = (SELECT ActualCalibrationDate FROM dbo.OrderDetailsItems
                                 WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item);
SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@Od, @Item, 1, @DeciderId, @DeciderId);
    DECLARE @OtherDate DATETIME2(0) = DATEADD(DAY, -3, ISNULL(@CalDate, SYSUTCDATETIME()));
    EXEC dbo.AssignProductIdentificationData @UserEmail = @Decider, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
        @ActualCalibrationDate = @OtherDate;
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5d identification: another calibration date refused', N'55001', CAST(@Err AS NVARCHAR(10)),
       IIF(@Err = 55001, N'PASS', N'FAIL');

SET @Err = NULL;
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@Od, @Item, 1, @DeciderId, @DeciderId);
    EXEC dbo.AssignProductIdentificationData @UserEmail = @Decider, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
        @ActualCalibrationDate = @CalDate, @SerialNumber = N'MBA1030T-SN';
    ROLLBACK;
END TRY
BEGIN CATCH
    SET @Err = ERROR_NUMBER();
    SET @S = LEFT(ERROR_MESSAGE(), 150);
    IF @@TRANCOUNT > 0 ROLLBACK;
END CATCH;
INSERT @Out SELECT N'5 review', N'5d identification: same date, new serial: saved', N'no error',
       IIF(@Err IS NULL, N'no error', CONCAT(@Err, N' ', @S)), IIF(@Err IS NULL, N'PASS', N'FAIL');

/* 5e the sensors table: flipping a master value's compensation flag is a result change */
IF @PointItem IS NULL OR NOT EXISTS (SELECT 1 FROM dbo.MeasurmentPointsToOrderDetailsItems
                                     WHERE OrderDetailsItemId = @PointItem AND IsDeleted = 0 AND MasterValue IS NOT NULL)
    INSERT @Out SELECT N'5 review', N'5e compensation flag', N'-', N'-', N'SKIP - no point with a master value';
ELSE
BEGIN
    DECLARE @Flipped NVARCHAR(MAX) =
        (SELECT @PointItem AS OrderDetailsItemId,
                JSON_QUERY((SELECT p.MeasurmentPointsToOrderDetailsItemId, p.MeasurmentPointName,
                                   p.MeasurmentPointCoordX, p.MeasurmentPointCoordY, p.SensorMeasurementDeviceId,
                                   p.ChannelNumber, p.MasterValue, p.MasterValueUnitId, p.AdditionalValue,
                                   p.AdditionalValueUnitId, p.StabilityValue, p.UncertancyValue, p.MeasuredValue,
                                   p.MeasuredValueUnitId, p.SerialNumber, p.MbaReportNumber, p.Tolerance, p.NominalValue,
                                   CAST(p.PairId AS NVARCHAR(50)) AS PairId,
                                   CAST(IIF(p.MasterValue IS NULL, ISNULL(p.MasterValueIsCompensated, 0),
                                            1 - ISNULL(p.MasterValueIsCompensated, 0)) AS BIT) AS MasterValueIsCompensated
                            FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
                            WHERE p.OrderDetailsItemId = @PointItem AND p.IsDeleted = 0
                            FOR JSON PATH, INCLUDE_NULL_VALUES)) AS Points
         FOR JSON PATH, INCLUDE_NULL_VALUES);
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@PointOd, @PointItem, 1, @DeciderId, @DeciderId);
        EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @Decider, @Data = @Flipped;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'5 review', N'5e a flipped compensation flag is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');
END;

/* 5f lastIssuedLevel counts the archive too */
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CalibrationReportFile (OrderDetailsItemId, MbaReportNumber, SourceKind, Variant, UpdateLevel,
                                      CoversFrom, CoversTo, StorageKey)
    VALUES (@Item, ISNULL(@Base, N'x'), 2, N'', 2, 1, 1, N'mba1030t/archive-u2.pdf');
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId,
                                          BaseMbaReportNumber)
    VALUES (@Od, @Item, 3, @DeciderId, @DeciderId, @Base);
    TRUNCATE TABLE #Rev;
    INSERT #Rev EXEC dbo.GetReportRevision @LoggedInUserEmail = @Decider, @OrderDetailsItemId = @Item, @OrderDetailId = @Od;
    SELECT @S = CONCAT(MAX(updateLevel), N'/', MAX(lastIssuedLevel)) FROM #Rev;
    INSERT @Out SELECT N'5 review', N'5f u3 open after archived u2: lastIssuedLevel 2', N'3/2', @S,
           IIF(@S = N'3/2', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'5 review', N'5f lastIssuedLevel', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 5g round 2: a serial corrected on the identification page reaches the sensor table (MBA-855);
      rejecting puts the report's and the table's serial back */
IF @PointItem IS NULL
    INSERT @Out SELECT N'5 review', N'5g reject restores the sensor table', N'-', N'-', N'SKIP - no live measuring points';
ELSE
BEGIN TRY
    BEGIN TRAN;
    INSERT dbo.CustomerPortalRequest (RequestType, CustomerId, SubmittedByEmail, OrderDetailsItemId, Reason)
    VALUES (N'ReportUpdate', @Cust, N'mba1030t@example.invalid', @PointItem, N'MBA1030T wrong serial');
    SET @Req = SCOPE_IDENTITY();
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CustomerPortalRequestId, CalibratorId,
                                          OpenedByUserId, BeforeSerialNumber, BeforeNextCalibrationDate,
                                          BeforeActualCalibrationDate, BeforeTolerance, BeforeHumidityTolerance,
                                          BeforeCalibrationStatusId, BeforeRemarksLockedDate, BeforePointValues)
    SELECT x.OrderDetailId, x.OrderDetailsItemId, 1, @Req, @DeciderId, @DeciderId, x.SerialNumber, x.NextCalibrationDate,
           x.ActualCalibrationDate, x.Tolerance, x.HumidityTolerance, x.CalibrationStatusId, x.RemarksLockedDate,
           (SELECT p.MeasurmentPointsToOrderDetailsItemId AS pointId, p.Tolerance AS tolerance,
                   p.SerialNumber AS serialNumber, p.MbaReportNumber AS mbaReportNumber
            FROM dbo.MeasurmentPointsToOrderDetailsItems AS p WHERE p.OrderDetailsItemId = x.OrderDetailsItemId AND p.IsDeleted = 0
            FOR JSON PATH, INCLUDE_NULL_VALUES)
    FROM dbo.OrderDetailsItems AS x WHERE x.OrderDetailId = @PointOd AND x.OrderDetailsItemId = @PointItem;

    DECLARE @PointsBefore NVARCHAR(MAX) =
        (SELECT p.MeasurmentPointsToOrderDetailsItemId, p.SerialNumber FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
         WHERE p.OrderDetailsItemId = @PointItem AND p.IsDeleted = 0 ORDER BY 1 FOR JSON PATH, INCLUDE_NULL_VALUES);
    DECLARE @PointSerialBefore NVARCHAR(100) = (SELECT SerialNumber FROM dbo.OrderDetailsItems
                                                WHERE OrderDetailId = @PointOd AND OrderDetailsItemId = @PointItem);

    EXEC dbo.AssignProductIdentificationData @UserEmail = @Decider, @OrderDetailId = @PointOd,
        @OrderDetailsItemId = @PointItem, @SerialNumber = N'MBA1030T-SN2';
    SELECT @N = COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
    WHERE OrderDetailsItemId = @PointItem AND IsDeleted = 0 AND SerialNumber = N'MBA1030T-SN2';

    TRUNCATE TABLE #Res;
    INSERT #Res EXEC dbo.ResolveCustomerPortalRequest @LoggedInUserEmail = @Decider, @CustomerPortalRequestId = @Req,
        @Status = N'Rejected', @ResolutionNotes = N'MBA1030T not our mistake';

    DECLARE @PointsAfter NVARCHAR(MAX) =
        (SELECT p.MeasurmentPointsToOrderDetailsItemId, p.SerialNumber FROM dbo.MeasurmentPointsToOrderDetailsItems AS p
         WHERE p.OrderDetailsItemId = @PointItem AND p.IsDeleted = 0 ORDER BY 1 FOR JSON PATH, INCLUDE_NULL_VALUES);
    SELECT @S = CONCAT(IIF(@N > 0, N'copied', N'not copied'), N'/',
                       IIF(@PointsAfter = @PointsBefore, N'table', N'?'), N'/',
                       IIF(EXISTS (SELECT 1 FROM dbo.OrderDetailsItems
                                   WHERE OrderDetailId = @PointOd AND OrderDetailsItemId = @PointItem
                                     AND ISNULL(SerialNumber, N'') = ISNULL(@PointSerialBefore, N'')), N'report', N'?'));
    INSERT @Out SELECT N'5 review', N'5g serial via identification, reject: report and table restored', N'copied/table/report', @S,
           IIF(@S = N'copied/table/report', N'PASS', N'FAIL');
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out SELECT N'5 review', N'5g reject restores the sensor table', N'no error', LEFT(ERROR_MESSAGE(), 200), N'FAIL';
END CATCH;

/* 5h round 2: the second measured value (RH) stays too - clearing its unit is refused */
DECLARE @RhUnit INT = (SELECT TOP (1) MeasurementDeviceUnitId FROM dbo.MeasurementDeviceUnits
                       WHERE ShortNameEn = N'%RH' AND IsDeleted = 0 ORDER BY MeasurementDeviceUnitId);
IF @RhUnit IS NULL
    INSERT @Out SELECT N'5 review', N'5h RH unit', N'-', N'-', N'SKIP - no %RH unit';
ELSE
BEGIN
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.OrderDetailsItems SET SecondaryMeasurementUnitId = @RhUnit
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@Od, @Item, 1, @DeciderId, @DeciderId);
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Decider, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
            @SecondaryMeasurementUnitId = N'';
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'5 review', N'5h clearing the RH unit is refused', N'55001', CAST(@Err AS NVARCHAR(10)),
           IIF(@Err = 55001, N'PASS', N'FAIL');

    /* and re-sending the stored RH unit passes */
    SET @Err = NULL;
    BEGIN TRY
        BEGIN TRAN;
        UPDATE dbo.OrderDetailsItems SET SecondaryMeasurementUnitId = @RhUnit
        WHERE OrderDetailId = @Od AND OrderDetailsItemId = @Item;
        INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
        VALUES (@Od, @Item, 1, @DeciderId, @DeciderId);
        DECLARE @RhUnitText NVARCHAR(50) = CAST(@RhUnit AS NVARCHAR(50));
        EXEC dbo.AssignProductIdentificationData @UserEmail = @Decider, @OrderDetailId = @Od, @OrderDetailsItemId = @Item,
            @SecondaryMeasurementUnitId = @RhUnitText;
        ROLLBACK;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
        SET @S = LEFT(ERROR_MESSAGE(), 150);
        IF @@TRANCOUNT > 0 ROLLBACK;
    END CATCH;
    INSERT @Out SELECT N'5 review', N'5h the stored RH unit re-sent: saved', N'no error',
           IIF(@Err IS NULL, N'no error', CONCAT(@Err, N' ', @S)), IIF(@Err IS NULL, N'PASS', N'FAIL');
END;

/* =============================================================================================
   Nothing left behind
   ============================================================================================= */
SELECT @N = (SELECT COUNT(*) FROM dbo.CustomerPortalRequest WHERE Reason LIKE N'MBA1030T%')
          + (SELECT COUNT(*) FROM dbo.CalibrationReportFile WHERE StorageKey LIKE N'mba1030t/%');
INSERT @Out SELECT N'9 cleanup', N'no test row left behind', N'0', CAST(@N AS NVARCHAR(10)), IIF(@N = 0, N'PASS', N'FAIL');

SELECT Seq, Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
