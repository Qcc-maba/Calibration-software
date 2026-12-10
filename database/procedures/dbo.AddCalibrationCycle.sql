/*
    dbo.AddCalibrationCycle                                                               MBA-1012
    ---------------------------------------------------------------------------------------------
    Adds a cycle to a device on an order line, or writes it again at the same key
    (OrderDetailsItemId, CalibrationCycleStartDate): an upsert that also revives a soft-deleted row
    at that key. Called by the app's addCalibrationCycle (devices.ts).

    The procedure existed on both servers without a file in git. It was written down on 2026-12-10
    from STAGE; PROD had the same body (only the spacing of CREATE differed).

    MBA-1012: @CycleUid is the id the browser made for the cycle (dbo.CalibrationCycles.CycleUid).
    - A new row, or a revived soft-deleted one, takes it: a revived row is a new cycle, so it
      never keeps the deleted cycle's id.
    - A live row at the key keeps its own: the same cycle written again (the graph's save after the
      autosave), or another browser's cycle at the same second - the first id stays.
    - NULL (an app from before this change), or an id another row already has: a fresh NEWID().
    Returns the row's CycleUid, so the caller can adopt the one actually stored.
*/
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

DECLARE @UserId INT = (SELECT ID FROM [dbo].[Users] WHERE Email = @UserEmail)

-- MBA-1012: an id already on another row (another key) is not taken again
IF @CycleUid IS NOT NULL AND EXISTS (SELECT 1 FROM [dbo].[CalibrationCycles]
                                     WHERE [CycleUid] = @CycleUid
                                       AND NOT ([OrderDetailsItemId] = @OrderDetailsItemId
                                                AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate))
    SET @CycleUid = NULL;

IF EXISTS (SELECT 1 FROM [dbo].[CalibrationCycles] WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate)
BEGIN
    UPDATE [dbo].[CalibrationCycles]
    SET [CalibrationCycleEndDate] = @CalibrationCycleEndDate,
        [CalibrationCycleStatusId] = @CalibrationCycleStatusId,
        [CalibrationCycleName] = @CalibrationCycleName,
        [UnitId] = @UnitId,
        [TestedValue] = @TestedValue,
        [SpecificationReferenceIds] = @SpecificationReferenceIds,
        [CalibrationCycleNameStatusId] = @CalibrationCycleNameStatusId,
        -- MBA-1012: a revived row is a new cycle; a live one keeps its id
        [CycleUid] = CASE WHEN [IsDeleted] = 1 THEN COALESCE(@CycleUid, NEWID()) ELSE [CycleUid] END,
        [IsDeleted] = 0,
        [UpdatedDate] = GETDATE(),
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

SELECT [CycleUid]
FROM [dbo].[CalibrationCycles]
WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND [CalibrationCycleStartDate] = @CalibrationCycleStartDate
END
GO
