-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index on dbo.CalibrationCycleMarkers needs them, and so does every
   procedure that writes the table (through dbo.MoveCalibrationCycleMarkers here). */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.UpdateCalibrationCycle                                                            MBA-1011
    ---------------------------------------------------------------------------------------------
    Changes a calibration cycle the calibrator edits in the wizard (the graph screen and Summary),
    including its start time. Called by the app's devices.updateCalibrationCycle, which until
    MBA-1011 ran the same steps as inline SQL.

    dbo.CalibrationCycles is keyed on (OrderDetailsItemId, CalibrationCycleStartDate), so a new start
    time is a new row:
      1. the row at the new start is revived (it was soft-deleted) or inserted,
         with every setting of the moving cycle copied onto it;
      2. the cycle's own id (CycleUid, MBA-1012) goes with it - the old row gets a fresh one first,
         since CycleUid is unique across all rows, soft-deleted ones included;
      3. its live measurement points, remarks (dbo.MoveCalibrationCycleRemarks), markers
         (dbo.MoveCalibrationCycleMarkers) and graph remarks (MBA-1148) move to the new start;
      4. the old row is soft-deleted.
    The same start time just updates the row.

    This is the one place a cycle is moved. A column added to dbo.CalibrationCycles must be added
    to BOTH copies below (the revive and the insert); database/tests/Test-UpdateCalibrationCycle.sql
    fails on a column the move does not carry.

    The moved cycle keeps its creator and creation date on both paths (MBA-1011, Jira 39307). Before,
    a revived row kept the deleted cycle's and an inserted one took a new date.

    The source row and the row at the new start are read under UPDLOCK + HOLDLOCK: a parallel
    dbo.AddCalibrationCycle at the new start (another PC) waits for this move, and then finds the
    moved cycle there.

    MBA-1030: while the report is being updated (dbo.CalibrationReportRevision Open) a moved or changed
    cycle is refused (55001, dbo.ThrowIfReportResultsLocked); an unchanged re-save still passes.

    No @Apply: this is the app's write path, like dbo.AddCalibrationCycle and dbo.DeleteCalibrationCycle.

    51040  Calibration cycle to update was not found       (no live cycle at @OriginalStartDate)
    51041  Calibration cycle start time already exists for this device
    55001  the report's results are locked (dbo.ThrowIfReportResultsLocked)

    One row: Action (Updated / Moved / Revived), CycleUid, MovedPoints, MovedRemarks, MovedMarkers.
*/
CREATE OR ALTER PROCEDURE dbo.UpdateCalibrationCycle
    @LoggedInUserEmail            NVARCHAR(255),
    @OrderDetailsItemId           INT,
    @OriginalStartDate            DATETIME2(0),
    @CalibrationCycleStartDate    DATETIME2(0),
    @CalibrationCycleEndDate      DATETIME2(0),
    @CalibrationCycleStatusId     INT,
    /* wider than their columns (200 / 100): a parameter cuts a too-long value off silently, the column write refuses
       it (2628) - as the app's inline UPDATE did (review of #165) */
    @CalibrationCycleName         NVARCHAR(4000) = NULL,
    @UnitId                       INT           = NULL,
    @TestedValue                  DECIMAL(18,6) = NULL,
    @SpecificationReferenceIds    NVARCHAR(4000) = NULL,
    @CalibrationCycleNameStatusId INT           = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1): some addresses are shared by several users (error 512 otherwise). An unknown user
       leaves UpdateUserID empty, as the inline code did. */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    DECLARE @SourceExists BIT = 0, @CycleUid UNIQUEIDENTIFIER, @TargetIsDeleted BIT;
    DECLARE @Action NVARCHAR(10), @MovedPoints INT = 0, @MovedRemarks INT = 0, @MovedMarkers INT = 0;

    IF @OriginalStartDate IS NULL OR @CalibrationCycleStartDate IS NULL
        THROW 51040, 'Calibration cycle to update was not found', 1;

    BEGIN TRANSACTION;

    SELECT @SourceExists = 1, @CycleUid = CycleUid
    FROM dbo.CalibrationCycles WITH (UPDLOCK, HOLDLOCK)
    WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
      AND IsDeleted = 0;

    IF @CalibrationCycleStartDate <> @OriginalStartDate
        SELECT @TargetIsDeleted = IsDeleted
        FROM dbo.CalibrationCycles WITH (UPDLOCK, HOLDLOCK)
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @CalibrationCycleStartDate;

    /* MBA-1030: the results of a report under correction are locked. Re-sending the cycle unchanged
       passes; moving it or changing anything refuses. */
    IF EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision
               WHERE OrderDetailsItemId = @OrderDetailsItemId AND Status = N'Open')
       AND (@OriginalStartDate <> @CalibrationCycleStartDate
            OR NOT EXISTS (
                SELECT CalibrationCycleEndDate, CalibrationCycleStatusId, CalibrationCycleName, UnitId,
                       TestedValue, SpecificationReferenceIds, CalibrationCycleNameStatusId
                FROM dbo.CalibrationCycles
                WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
                  AND IsDeleted = 0
                INTERSECT
                SELECT @CalibrationCycleEndDate, @CalibrationCycleStatusId, @CalibrationCycleName, @UnitId,
                       @TestedValue, @SpecificationReferenceIds, @CalibrationCycleNameStatusId))
        EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

    IF @TargetIsDeleted = 0
        THROW 51041, 'Calibration cycle start time already exists for this device', 1;

    IF @SourceExists = 0
        THROW 51040, 'Calibration cycle to update was not found', 1;

    IF @CalibrationCycleStartDate = @OriginalStartDate
    BEGIN
        UPDATE dbo.CalibrationCycles
        SET CalibrationCycleEndDate = @CalibrationCycleEndDate,
            CalibrationCycleStatusId = @CalibrationCycleStatusId,
            CalibrationCycleName = @CalibrationCycleName,
            UnitId = @UnitId,
            TestedValue = @TestedValue,
            SpecificationReferenceIds = @SpecificationReferenceIds,
            CalibrationCycleNameStatusId = @CalibrationCycleNameStatusId,
            UpdatedDate = SYSUTCDATETIME(),
            UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
          AND IsDeleted = 0;

        SET @Action = N'Updated';
    END
    ELSE
    BEGIN
        /* the id moves with the cycle: the old row gets a fresh one first (CycleUid is unique) */
        UPDATE dbo.CalibrationCycles SET CycleUid = NEWID()
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
          AND IsDeleted = 0;

        IF @TargetIsDeleted = 1
        BEGIN
            /* one row: the key is the primary key, and the check above made sure it is a deleted one */
            UPDATE target
            SET target.CalibrationCycleEndDate = @CalibrationCycleEndDate,
                target.CalibrationCycleStatusId = @CalibrationCycleStatusId,
                target.CalibrationCycleName = @CalibrationCycleName,
                target.UnitId = @UnitId,
                target.TestedValue = @TestedValue,
                target.SpecificationReferenceIds = @SpecificationReferenceIds,
                target.CalibrationCycleNameStatusId = @CalibrationCycleNameStatusId,
                target.CreatedUserID = source.CreatedUserID,
                target.CreatedDate = source.CreatedDate,
                /* MBA-980: the chamber / Summary settings */
                target.ToleranceValue = source.ToleranceValue,
                target.ToleranceStart = source.ToleranceStart,
                target.ToleranceEnd = source.ToleranceEnd,
                target.Resolution = source.Resolution,
                target.Uncertainty = source.Uncertainty,
                target.StabilityThreshold = source.StabilityThreshold,
                target.UniformityThreshold = source.UniformityThreshold,
                target.DisplayValue = source.DisplayValue,
                target.DisplayResolution = source.DisplayResolution,
                target.IsDisplayEnabled = source.IsDisplayEnabled,
                target.IsTargetValueEnabled = source.IsTargetValueEnabled,
                target.ControllerTypeStatusId = source.ControllerTypeStatusId,
                target.ControllerManufacturer = source.ControllerManufacturer,
                target.ControllerModel = source.ControllerModel,
                target.CalculationResolution = source.CalculationResolution,
                /* MBA-800: the second measured value */
                target.SecondaryUnitId = source.SecondaryUnitId,
                target.SecondaryTestedValue = source.SecondaryTestedValue,
                target.SecondaryToleranceValue = source.SecondaryToleranceValue,
                target.SecondaryToleranceStart = source.SecondaryToleranceStart,
                target.SecondaryToleranceEnd = source.SecondaryToleranceEnd,
                target.SecondaryResolution = source.SecondaryResolution,
                target.SecondaryUncertainty = source.SecondaryUncertainty,
                target.SecondaryStabilityThreshold = source.SecondaryStabilityThreshold,
                target.SecondaryUniformityThreshold = source.SecondaryUniformityThreshold,
                target.SecondaryDisplayValue = source.SecondaryDisplayValue,
                target.SecondaryDisplayResolution = source.SecondaryDisplayResolution,
                target.SecondaryIsDisplayEnabled = source.SecondaryIsDisplayEnabled,
                target.SecondaryIsTargetValueEnabled = source.SecondaryIsTargetValueEnabled,
                target.SecondaryCalculationResolution = source.SecondaryCalculationResolution,
                target.CycleUid = @CycleUid,
                target.IsDeleted = 0,
                target.UpdatedDate = SYSUTCDATETIME(),
                target.UpdateUserID = @UserId
            FROM dbo.CalibrationCycles AS target
            JOIN dbo.CalibrationCycles AS source
              ON source.OrderDetailsItemId = target.OrderDetailsItemId
             AND source.CalibrationCycleStartDate = @OriginalStartDate AND source.IsDeleted = 0
            WHERE target.OrderDetailsItemId = @OrderDetailsItemId
              AND target.CalibrationCycleStartDate = @CalibrationCycleStartDate
              AND target.IsDeleted = 1;

            SET @Action = N'Revived';
        END
        ELSE
        BEGIN
            INSERT INTO dbo.CalibrationCycles
                (OrderDetailsItemId, CalibrationCycleStartDate, CalibrationCycleEndDate, CalibrationCycleStatusId,
                 CalibrationCycleName, UnitId, TestedValue, SpecificationReferenceIds, CalibrationCycleNameStatusId,
                 CreatedUserID, CreatedDate, UpdatedDate, UpdateUserID,
                 ToleranceValue, ToleranceStart, ToleranceEnd, Resolution, Uncertainty, StabilityThreshold,
                 UniformityThreshold, DisplayValue, DisplayResolution, IsDisplayEnabled, IsTargetValueEnabled,
                 ControllerTypeStatusId, ControllerManufacturer, ControllerModel, CalculationResolution,
                 SecondaryUnitId, SecondaryTestedValue, SecondaryToleranceValue, SecondaryToleranceStart,
                 SecondaryToleranceEnd, SecondaryResolution, SecondaryUncertainty, SecondaryStabilityThreshold,
                 SecondaryUniformityThreshold, SecondaryDisplayValue, SecondaryDisplayResolution,
                 SecondaryIsDisplayEnabled, SecondaryIsTargetValueEnabled, SecondaryCalculationResolution,
                 CycleUid)
            SELECT OrderDetailsItemId, @CalibrationCycleStartDate, @CalibrationCycleEndDate, @CalibrationCycleStatusId,
                   @CalibrationCycleName, @UnitId, @TestedValue, @SpecificationReferenceIds, @CalibrationCycleNameStatusId,
                   CreatedUserID, CreatedDate, SYSUTCDATETIME(), @UserId,
                   ToleranceValue, ToleranceStart, ToleranceEnd, Resolution, Uncertainty, StabilityThreshold,
                   UniformityThreshold, DisplayValue, DisplayResolution, IsDisplayEnabled, IsTargetValueEnabled,
                   ControllerTypeStatusId, ControllerManufacturer, ControllerModel, CalculationResolution,
                   SecondaryUnitId, SecondaryTestedValue, SecondaryToleranceValue, SecondaryToleranceStart,
                   SecondaryToleranceEnd, SecondaryResolution, SecondaryUncertainty, SecondaryStabilityThreshold,
                   SecondaryUniformityThreshold, SecondaryDisplayValue, SecondaryDisplayResolution,
                   SecondaryIsDisplayEnabled, SecondaryIsTargetValueEnabled, SecondaryCalculationResolution,
                   @CycleUid
            FROM dbo.CalibrationCycles
            WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
              AND IsDeleted = 0;

            SET @Action = N'Moved';
        END

        UPDATE dbo.MeasurmentPointsToCalibrationCycles
        SET CalibrationCycleStartDate = @CalibrationCycleStartDate, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
          AND IsDeleted = 0;
        SET @MovedPoints = @@ROWCOUNT;

        UPDATE dbo.CalibrationCycles
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationCycleStartDate = @OriginalStartDate
          AND IsDeleted = 0;

        EXEC dbo.MoveCalibrationCycleRemarks
            @LoggedInUserEmail = @LoggedInUserEmail, @OrderDetailsItemId = @OrderDetailsItemId,
            @OriginalStartDate = @OriginalStartDate, @NewStartDate = @CalibrationCycleStartDate,
            @Moved = @MovedRemarks OUTPUT, @ReturnResult = 0;

        EXEC dbo.MoveCalibrationCycleMarkers
            @LoggedInUserEmail = @LoggedInUserEmail, @OrderDetailsItemId = @OrderDetailsItemId,
            @OriginalStartDate = @OriginalStartDate, @NewStartDate = @CalibrationCycleStartDate,
            @Moved = @MovedMarkers OUTPUT, @ReturnResult = 0;

        /* MBA-1148: the graph remarks go with the cycle. Remarks left live on a revived target are retired
           first, so the moved set is not mixed with old ones (as the markers' move does). The remark times are
           absolute: a new start does not move them on the graph. */
        IF OBJECT_ID('dbo.CalibrationCycleGraphRemarks', 'U') IS NOT NULL
        BEGIN
            UPDATE dbo.CalibrationCycleGraphRemarks
            SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
            WHERE OrderDetailsItemId = @OrderDetailsItemId
              AND CalibrationCycleStartDate = @CalibrationCycleStartDate
              AND IsDeleted = 0;

            UPDATE dbo.CalibrationCycleGraphRemarks
            SET CalibrationCycleStartDate = @CalibrationCycleStartDate, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
            WHERE OrderDetailsItemId = @OrderDetailsItemId
              AND CalibrationCycleStartDate = @OriginalStartDate
              AND IsDeleted = 0;
        END
    END

    COMMIT TRANSACTION;

    SELECT Action = @Action, CycleUid = @CycleUid,
           MovedPoints = @MovedPoints, MovedRemarks = @MovedRemarks, MovedMarkers = @MovedMarkers;
END;
GO
