-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.AddCalibrationCycle                                                               MBA-1012
    ---------------------------------------------------------------------------------------------
    Adds a cycle to a device on an order line, or writes it again at the same key
    (OrderDetailsItemId, CalibrationCycleStartDate): an upsert that also revives a soft-deleted row
    at that key. Called by the app's addCalibrationCycle (devices.ts).

    The procedure existed on both servers without a file in git. It was written down on 2026-12-10
    from STAGE; PROD had the same body (only the spacing of CREATE differed).

    MBA-1012: @CycleUid is the id the browser made for the cycle (dbo.CalibrationCycles.CycleUid).
    - A new row takes it.
    - A soft-deleted row revived at the key is a new cycle: it takes the id sent (never the deleted
      cycle's own), its creator and creation date, and starts with no settings - the deleted cycle's
      chamber, Summary and Secondary* settings are cleared (the app saves the new cycle's right after).
    - A live row at the key keeps its own: the same cycle written again (the graph's save after the
      autosave), or another browser's cycle at the same second - the first id stays.
    - NULL (an app from before this change), or an id another row already has: a fresh NEWID().
    Returns the row's CycleUid, so the caller can adopt the one actually stored.

    The checks and the write are one transaction, the reads under UPDLOCK + HOLDLOCK: two saves of
    the same new cycle at the same moment (the autosave and the graph's save, or two browsers) no
    longer both insert - the second waits and takes the update path.

    Deploy database/schema/dbo.CalibrationCycles.CycleUid.sql first: without the column this
    procedure does not compile (207).

    MBA-1030: while the report is being updated (dbo.CalibrationReportRevision Open) a new, revived
    or changed cycle is refused (55001, dbo.ThrowIfReportResultsLocked); the autosave's unchanged
    re-save of a live cycle still passes.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE [dbo].[AddCalibrationCycle]
@UserEmail NVARCHAR(50),
@OrderDetailsItemId INT,
@CalibrationCycleStartDate DATETIME2(0),
@CalibrationCycleEndDate DATETIME2(0),
@CalibrationCycleName NVARCHAR(200),
@UnitId INT,
@TestedValue DECIMAL(18,6),
@SpecificationReferenceIds NVARCHAR(100),
@CalibrationCycleStatusId INT = NULL,
@CalibrationCycleNameStatusId INT = NULL,
@CycleUid UNIQUEIDENTIFIER = NULL
AS
BEGIN
SET NOCOUNT ON;
SET XACT_ABORT ON;

-- MBA-1025: Users.Email is not unique - take one row, the active one first
DECLARE @UserId INT = (SELECT TOP (1) ID FROM [dbo].[Users] WHERE Email = @UserEmail ORDER BY IsActive DESC, ID);
DECLARE @AtKeyIsDeleted BIT, @AtKeyUid UNIQUEIDENTIFIER;

BEGIN TRANSACTION;

-- MBA-1012: the row at the key, locked until the write, so a second save of the same cycle waits for this one
SELECT @AtKeyIsDeleted = [IsDeleted], @AtKeyUid = [CycleUid]
FROM [dbo].[CalibrationCycles] WITH (UPDLOCK, HOLDLOCK)
WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate;

-- MBA-1030: the results of a report under correction are locked. The autosave writes the same live
-- cycle again on every visit, so an unchanged re-save passes; a new, revived or changed cycle does not.
IF EXISTS (SELECT 1 FROM [dbo].[CalibrationReportRevision]
           WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [Status] = N'Open')
   AND NOT (@AtKeyIsDeleted = 0
            AND EXISTS (SELECT [CalibrationCycleEndDate], [CalibrationCycleStatusId], [CalibrationCycleName], [UnitId],
                               [TestedValue], [SpecificationReferenceIds], [CalibrationCycleNameStatusId]
                        FROM [dbo].[CalibrationCycles]
                        WHERE [OrderDetailsItemId] = @OrderDetailsItemId
                          AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate
                        INTERSECT
                        SELECT @CalibrationCycleEndDate, @CalibrationCycleStatusId, @CalibrationCycleName, @UnitId,
                               @TestedValue, @SpecificationReferenceIds, @CalibrationCycleNameStatusId))
    EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

-- MBA-1012: an id already on another row is not taken again, nor the deleted cycle's own at this key
IF @CycleUid IS NOT NULL
   AND (@CycleUid = @AtKeyUid AND @AtKeyIsDeleted = 1
        OR EXISTS (SELECT 1 FROM [dbo].[CalibrationCycles] WITH (UPDLOCK, HOLDLOCK)
                   WHERE [CycleUid] = @CycleUid
                     AND NOT ([OrderDetailsItemId] = @OrderDetailsItemId
                              AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate)))
    SET @CycleUid = NULL;

IF @AtKeyIsDeleted = 0
BEGIN
    -- the same cycle written again: it keeps its id and its settings
    UPDATE [dbo].[CalibrationCycles]
    SET [CalibrationCycleEndDate] = @CalibrationCycleEndDate,
        [CalibrationCycleStatusId] = @CalibrationCycleStatusId,
        [CalibrationCycleName] = @CalibrationCycleName,
        [UnitId] = @UnitId,
        [TestedValue] = @TestedValue,
        [SpecificationReferenceIds] = @SpecificationReferenceIds,
        [CalibrationCycleNameStatusId] = @CalibrationCycleNameStatusId,
        [UpdatedDate] = SYSUTCDATETIME(),
        [UpdateUserID] = @UserId
    WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate
END
ELSE IF @AtKeyIsDeleted = 1
BEGIN
    -- MBA-1012: a soft-deleted row revived at the key is a new cycle - new id, new creator, no old settings
    UPDATE [dbo].[CalibrationCycles]
    SET [CalibrationCycleEndDate] = @CalibrationCycleEndDate,
        [CalibrationCycleStatusId] = @CalibrationCycleStatusId,
        [CalibrationCycleName] = @CalibrationCycleName,
        [UnitId] = @UnitId,
        [TestedValue] = @TestedValue,
        [SpecificationReferenceIds] = @SpecificationReferenceIds,
        [CalibrationCycleNameStatusId] = @CalibrationCycleNameStatusId,
        [CycleUid] = COALESCE(@CycleUid, NEWID()),
        [CreatedUserID] = @UserId,
        [CreatedDate] = SYSUTCDATETIME(),
        [ToleranceValue] = NULL, [ToleranceStart] = NULL, [ToleranceEnd] = NULL, [Resolution] = NULL,
        [Uncertainty] = NULL, [StabilityThreshold] = NULL, [UniformityThreshold] = NULL,
        [DisplayValue] = NULL, [DisplayResolution] = NULL, [IsDisplayEnabled] = NULL,
        [IsTargetValueEnabled] = NULL, [ControllerTypeStatusId] = NULL, [ControllerManufacturer] = NULL,
        [ControllerModel] = NULL, [CalculationResolution] = NULL,
        [SecondaryUnitId] = NULL, [SecondaryTestedValue] = NULL, [SecondaryToleranceValue] = NULL,
        [SecondaryToleranceStart] = NULL, [SecondaryToleranceEnd] = NULL, [SecondaryResolution] = NULL,
        [SecondaryUncertainty] = NULL, [SecondaryStabilityThreshold] = NULL,
        [SecondaryUniformityThreshold] = NULL, [SecondaryDisplayValue] = NULL,
        [SecondaryDisplayResolution] = NULL, [SecondaryIsDisplayEnabled] = NULL,
        [SecondaryIsTargetValueEnabled] = NULL, [SecondaryCalculationResolution] = NULL,
        [IsDeleted] = 0,
        [UpdatedDate] = SYSUTCDATETIME(),
        [UpdateUserID] = @UserId
    WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate
END
ELSE
BEGIN
    INSERT INTO [dbo].[CalibrationCycles]
               ([OrderDetailsItemId]
               ,[CalibrationCycleStartDate]
               ,[CalibrationCycleEndDate]
               ,[CalibrationCycleStatusId]
               ,[CreatedUserID]
               ,[CalibrationCycleName]
               ,[UnitId]
               ,[TestedValue]
               ,[SpecificationReferenceIds]
               ,[CalibrationCycleNameStatusId]
               ,[CycleUid]
               )
         VALUES
               (@OrderDetailsItemId,
                @CalibrationCycleStartDate,
                @CalibrationCycleEndDate,
                @CalibrationCycleStatusId,
                @UserId,
                @CalibrationCycleName,
                @UnitId,
                @TestedValue,
                @SpecificationReferenceIds,
                @CalibrationCycleNameStatusId,
                COALESCE(@CycleUid, NEWID())
                )
END

COMMIT TRANSACTION;

SELECT [CycleUid]
FROM [dbo].[CalibrationCycles]
WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate
END
GO
