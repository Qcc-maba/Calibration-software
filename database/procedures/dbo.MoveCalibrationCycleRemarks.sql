-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER to OFF):
   dbo.CalibrationRemarks has a filtered index (IX_CalibrationRemarks_Item) whose key the UPDATE below changes, and
   a procedure keeps the settings it was created with - OFF fails every move with remarks (1934), and since MBA-1011
   rolls back the whole dbo.UpdateCalibrationCycle (review of #165). */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.MoveCalibrationCycleRemarks                                                        MBA-848
    ---------------------------------------------------------------------------------------------
    Carries a cycle's remarks to its new start time when the calibrator changes it.

    dbo.CalibrationCycles is keyed on (OrderDetailsItemId, CalibrationCycleStartDate), and
    dbo.UpdateCalibrationCycle (MBA-1011; before it, the app's inline updateCalibrationCycle) changes
    a start time by inserting a new cycle row and soft-deleting the old one. Without this call the
    remarks stay on the deleted row and drop out of dbo.GetCalibrationRemarks. It is called inside
    that same transaction, AFTER the new cycle row exists (the foreign key needs it) - the same
    place the measurement points move.

    A deleted cycle never keeps live remarks - dbo.DeleteCalibrationCycle retires them, and this
    procedure moves them off the cycle the app then deletes - so a cycle revived at the new start
    time brings none back with it.

    No @Apply: this is one step of the app's cycle update, not a standalone change, and a default
    dry run there would drop the remarks silently. Moving does not change a remark's text, so it
    runs on a locked (signed) report too.

    Nothing to move, or the same time on both sides, writes nothing. One row: Moved - or, with
    @ReturnResult = 0 (MBA-1011: dbo.UpdateCalibrationCycle, which returns its own single row), no
    row, and the count in @Moved OUTPUT only.
*/
CREATE OR ALTER PROCEDURE dbo.MoveCalibrationCycleRemarks
    @LoggedInUserEmail  NVARCHAR(255),
    @OrderDetailsItemId INT,
    @OriginalStartDate  DATETIME2(0),
    @NewStartDate       DATETIME2(0),
    @Moved              INT = NULL OUTPUT,
    @ReturnResult       BIT = 1
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* TOP (1) (MBA-1011): some addresses are shared by several users (error 512 otherwise) */
    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    SET @Moved = 0;

    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @OriginalStartDate IS NULL OR @NewStartDate IS NULL
        THROW 51000, 'Both the original and the new start time are needed.', 1;

    IF @OriginalStartDate <> @NewStartDate
       AND EXISTS (SELECT 1 FROM dbo.CalibrationRemarks
                   WHERE OrderDetailsItemId = @OrderDetailsItemId
                     AND Scope = N'Cycle'
                     AND CalibrationCycleStartDate = @OriginalStartDate
                     AND IsDeleted = 0)
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                       WHERE OrderDetailsItemId = @OrderDetailsItemId
                         AND CalibrationCycleStartDate = @NewStartDate)
            THROW 51000, 'No calibration cycle at the new start time yet - insert it before moving its remarks.', 1;

        UPDATE dbo.CalibrationRemarks
        SET CalibrationCycleStartDate = @NewStartDate, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId
          AND Scope = N'Cycle'
          AND CalibrationCycleStartDate = @OriginalStartDate
          AND IsDeleted = 0;
        SET @Moved = @@ROWCOUNT;
    END;

    IF @ReturnResult = 1
        SELECT Moved = @Moved;
END;
GO
