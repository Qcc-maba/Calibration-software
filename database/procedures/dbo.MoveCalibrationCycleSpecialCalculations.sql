/* QUOTED_IDENTIFIER / ANSI_NULLS ON, whatever client deploys this (sqlcmd defaults QUOTED_IDENTIFIER
   to OFF): the filtered unique index on dbo.CalibrationCycleSpecialCalculations needs them, and so
   does every procedure that writes the table, which keeps the settings it was created with. */
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.MoveCalibrationCycleSpecialCalculations                                            MBA-502
    ---------------------------------------------------------------------------------------------
    Carries a cycle's Special Calculations to its new start time when the calibrator changes it -
    the copy of dbo.MoveCalibrationCycleMarkers for dbo.CalibrationCycleSpecialCalculations, called
    in the same place.

    dbo.CalibrationCycles is keyed on its start time: dbo.UpdateCalibrationCycle changes a start time
    by inserting a new cycle row and soft-deleting the old one. Without this call the calculations
    stay on the deleted row and drop out of dbo.GetCalibrationCycleSpecialCalculations. It is called
    inside that same transaction, AFTER the new cycle row exists (the foreign key needs it).

    Only the key moves: the ranges are absolute times, and the channel rows hang on the calculation's
    id. Calculations left live on the target cycle (it was revived from a deleted row that still had
    some) are retired whenever the start time changes, even when the moving cycle has none of its
    own, so one live calculation of each type per cycle still holds and a cycle never shows another
    cycle's results. (dbo.MoveCalibrationCycleMarkers retires leftovers only when it moves markers.)

    No @Apply: this is one step of the app's cycle update, not a standalone change, and a default dry
    run there would drop the calculations silently.

    The same time on both sides writes nothing; a different time with nothing on either side writes nothing. One row: Moved - or, with
    @ReturnResult = 0 (dbo.UpdateCalibrationCycle, which returns its own single row), no row, and the
    count in @Moved OUTPUT only.

    MBA-1030: refuses (55001, dbo.ThrowIfReportResultsLocked) while the report is being updated (an
    Open dbo.CalibrationReportRevision), as the markers' move does.
*/
CREATE OR ALTER PROCEDURE dbo.MoveCalibrationCycleSpecialCalculations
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
    /* MBA-1030: the results of a report under correction are locked */
    EXEC dbo.ThrowIfReportResultsLocked @OrderDetailsItemId = @OrderDetailsItemId;

    DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @LoggedInUserEmail ORDER BY ID);
    SET @Moved = 0;

    IF @UserId IS NULL
        THROW 51000, 'Unknown user.', 1;
    IF @OriginalStartDate IS NULL OR @NewStartDate IS NULL
        THROW 51000, 'Both the original and the new start time are needed.', 1;

    IF @OriginalStartDate <> @NewStartDate
    BEGIN
        DECLARE @HasOwn BIT = CASE WHEN EXISTS (SELECT 1 FROM dbo.CalibrationCycleSpecialCalculations
                                                WHERE OrderDetailsItemId = @OrderDetailsItemId
                                                  AND CalibrationCycleStartDate = @OriginalStartDate
                                                  AND IsDeleted = 0)
                                   THEN 1 ELSE 0 END;

        IF @HasOwn = 1
           AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationCycles
                           WHERE OrderDetailsItemId = @OrderDetailsItemId
                             AND CalibrationCycleStartDate = @NewStartDate)
            THROW 51000, 'No calibration cycle at the new start time yet - insert it before moving its special calculations.', 1;

        BEGIN TRANSACTION;

        /* leftovers on the target (a revived row) go whether or not the moving cycle has any of its
           own: a cycle with none must not arrive carrying a deleted cycle's results (review of #188) */
        UPDATE dbo.CalibrationCycleSpecialCalculations
        SET IsDeleted = 1, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
        WHERE OrderDetailsItemId = @OrderDetailsItemId
          AND CalibrationCycleStartDate = @NewStartDate
          AND IsDeleted = 0;

        IF @HasOwn = 1
        BEGIN
            UPDATE dbo.CalibrationCycleSpecialCalculations
            SET CalibrationCycleStartDate = @NewStartDate, UpdatedDate = SYSUTCDATETIME(), UpdateUserID = @UserId
            WHERE OrderDetailsItemId = @OrderDetailsItemId
              AND CalibrationCycleStartDate = @OriginalStartDate
              AND IsDeleted = 0;
            SET @Moved = @@ROWCOUNT;
        END;

        COMMIT TRANSACTION;
    END;

    IF @ReturnResult = 1
        SELECT Moved = @Moved;
END;
GO
