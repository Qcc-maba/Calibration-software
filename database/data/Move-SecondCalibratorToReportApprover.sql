/*
    Move-SecondCalibratorToReportApprover                                                  MBA-1005
    ---------------------------------------------------------------------------------------------
    Why: until MBA-1005 the second signature on a report was Calibrator 2 (SecondCalibratorId).
    MBA-1005 moves it to dbo.OrderDetailsItems.ReportApproverId, and Calibrator 2 becomes a trainee
    who is printed by name only. A line saved before that has its second signer in the wrong column:
    the app no longer sends that person to the report to sign it, prints them as a trainee, and asks
    Calibrator 1 to pick an approver (review of app PR #243).

    This moves the old second signer into ReportApproverId and empties SecondCalibratorId, on every
    live line that has a Calibrator 2 and no approver yet. Signed lines are moved too: Calibrator 2
    signed them second, so they are approvers in the new terms, and a report regenerated later
    should not print them as trainees.

    A line whose Calibrator 2 is its own Calibrator 1 only has Calibrator 2 emptied (review of PR
    #100): that person never signed second, and as approver of a customer that requires a second
    person every later save of the line would be refused.

    Measured 2026-12-07 (live and deleted lines with a Calibrator 2):
      PROD  :  11 lines, all unsigned, all the same person (user 2017), none equal to Calibrator 1.
      STAGE : 100 lines, 99 unsigned, 6 people, 6 where Calibrator 2 = Calibrator 1, 2 deleted.

    Run order - REQUIRED, not optional: after schema/dbo.OrderDetailsItems.ReportApproverId.sql and
    BEFORE the MBA-1005 procedures (dbo.SetReportDisplayOptions refuses only the approver, so until
    this has run, lines saved before MBA-1005 have no second signer guarded) and the app build.
    The old second signers are NOT given Users.CanApproveReports here; that is a separate decision. dbo.AssignProductIdentificationData accepts a stored approver re-sent
    as is, so these lines still save before anyone is authorized.

    @Apply = 0 (default) lists what would change and writes nothing. Idempotent: a second run
    reports 0.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

DROP TABLE IF EXISTS #Move;
SELECT i.OrderDetailId, i.OrderDetailsItemId, i.MainCalibratorId, i.SecondCalibratorId,
       IIF(i.RemarksLockedDate IS NULL, N'unsigned', N'signed') AS ReportState,
       IIF(i.SecondCalibratorId = i.MainCalibratorId, N'clear Calibrator 2', N'move to approver') AS Action
INTO #Move
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0
  AND i.SecondCalibratorId IS NOT NULL
  AND i.ReportApproverId IS NULL;

SELECT Action, COUNT(*) AS Lines,
       SUM(IIF(ReportState = N'unsigned', 1, 0)) AS Unsigned,
       SUM(IIF(ReportState = N'signed', 1, 0)) AS Signed,
       COUNT(DISTINCT SecondCalibratorId) AS People
FROM #Move
GROUP BY Action;

SELECT m.SecondCalibratorId AS NewReportApproverId, u.Email, u.IsActive, u.CanApproveReports, COUNT(*) AS Lines
FROM #Move AS m
LEFT JOIN dbo.Users AS u ON u.ID = m.SecondCalibratorId
WHERE m.Action = N'move to approver'
GROUP BY m.SecondCalibratorId, u.Email, u.IsActive, u.CanApproveReports
ORDER BY Lines DESC;

IF @Apply = 1
BEGIN
    BEGIN TRANSACTION;

    DECLARE @Moved INT, @Cleared INT;

    UPDATE i
    SET i.ReportApproverId = i.SecondCalibratorId,
        i.SecondCalibratorId = NULL
    FROM dbo.OrderDetailsItems AS i
    JOIN #Move AS m ON m.OrderDetailId = i.OrderDetailId AND m.OrderDetailsItemId = i.OrderDetailsItemId
    WHERE m.Action = N'move to approver'
      AND i.ReportApproverId IS NULL AND i.SecondCalibratorId IS NOT NULL;
    SET @Moved = @@ROWCOUNT;

    UPDATE i
    SET i.SecondCalibratorId = NULL
    FROM dbo.OrderDetailsItems AS i
    JOIN #Move AS m ON m.OrderDetailId = i.OrderDetailId AND m.OrderDetailsItemId = i.OrderDetailsItemId
    WHERE m.Action = N'clear Calibrator 2'
      AND i.ReportApproverId IS NULL AND i.SecondCalibratorId = i.MainCalibratorId;
    SET @Cleared = @@ROWCOUNT;

    SELECT @Moved AS LinesMovedToApprover, @Cleared AS LinesClearedCalibrator2;

    COMMIT;
END
ELSE
    SELECT N'Dry run: nothing written. Set @Apply = 1 to apply the actions above.' AS Note;
