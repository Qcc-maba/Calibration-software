/*
    dbo.fnCalibrationConclusion                                                          MBA-1074
    ---------------------------------------------------------------------------------------------
    The result of one calibration (an order line), as Priority's conclusion code - 99 met,
    37 did not meet, 38 calibration waiver, 39 cannot be determined, 40 use according to the
    results report, 45 multiple conclusions - or NULL when nothing records one. The customer portal
    and calibration history show it (Lilach, MBA-1074 39396: every conclusion must reach the portal).

    Only an ISSUED result counts, never a draft (review of PR #175, rounds 1 and 2). The app's saved
    verdict (OrderDetailsItems.CalibrationConclusion) is the latest GENERATED report's: it is written
    before either signature, and again when the calibrator fixes a report the approver has not signed.
    What was issued is what the approver signed: the conclusion of the Doc's latest accepted H2 in
    dbo.PriorityStatusOutbox (dbo.RecordPriorityStatusEvent copies it there from the GR / UG it signs).
    While a correction is being made, the last H2 is still the issued report's, until the update is
    signed.

    Taken from, in order:
      1. When the app reports the calibration to Priority (its AC is being sent: Pending, Sent, Loaded or
         Rejected - the list dbo.RecordPriorityStatusEvent uses): the conclusion of its latest accepted
         H2, and nothing else - Priority's log holds only what the app sent, including the GR of a report
         nobody has approved yet. NULL until the approver signs.
         An AC recorded as ReportOnly (the dry run, dbo.PriorityStatusWriteMode) was never sent, so the
         official result is still MABA 2000's: Priority's log first, then the app's H2 - never the saved
         draft, since the approver's signature is recorded (review of PR #175, round 3).
      2. Otherwise Priority's calibration log (dbo.PriorityCalibrationStatusLog.Conclusion, mirrored
         hourly): the latest step of the Doc that carries a conclusion. This is where a MABA 2000
         calibration's result lives: on PROD, 6,935 of 6,949 lines created in the six months to
         2026-12-28 that the app did not open have no device status at all, while 119,263 of 123,598
         GR steps in Priority carry a conclusion. For a Doc MABA 2000 owns, a verdict generated in the
         app (its steps are refused) does not count.
      3. Otherwise - an app calibration with no outbox history, done while the write mode was Off - the
         saved verdict once the report is locked (RemarksLockedDate, the calibrator's Send); while a
         correction is open, the issued verdict kept on the revision (BeforeCalibrationConclusion).
         Without the outbox the approver's signature is not recorded, so the calibrator's is the cut-off.
      4. The device status, for a line older than all of this (same mapping as
         dbo.RecordPriorityStatusEvent; by status name, the ids differ between STAGE and PROD).

    Inline, so a list of thousands of devices stays one plan: use with OUTER APPLY and pass the
    line's own columns. (OrderDetailId, OrderDetailsItemId) is the line's key; the item id alone is
    not unique (database/CLAUDE.md).
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER FUNCTION dbo.fnCalibrationConclusion
(
    @OrderDetailId         INT,
    @OrderDetailsItemId    INT,
    @Doc                   INT,
    @CalibrationConclusion VARCHAR(2),
    @RemarksLockedDate     DATETIME2(0),
    @CalibrationStatusId   INT
)
RETURNS TABLE
AS
RETURN
    SELECT CalibrationConclusion = CAST(
               CASE WHEN a.AcState IN ('Pending', 'Sent', 'Loaded', 'Rejected')
                    THEN a.AppH2
                    WHEN a.AcState IS NOT NULL   /* ReportOnly: a dry run, never sent */
                    THEN COALESCE(a.LogConclusion, a.AppH2)
                    ELSE COALESCE(
                             a.LogConclusion,
                             CASE WHEN a.OpenRevisionId IS NOT NULL THEN a.BeforeConclusion
                                  WHEN @RemarksLockedDate IS NOT NULL THEN @CalibrationConclusion END,
                             (SELECT CASE s.StatusDescriptionENG
                                         WHEN 'TestedMetTheStandard'          THEN '99'
                                         WHEN 'TestedDidn''tMeetTheStandards' THEN '37'
                                         WHEN 'CannotBeDetermined'            THEN '39'
                                     END
                              FROM dbo.Statuses AS s
                              WHERE s.StatusId = @CalibrationStatusId))
               END AS VARCHAR(2))
    FROM (SELECT
              /* the state of the app's own AC, as dbo.RecordPriorityStatusEvent reads it */
              AcState = (SELECT TOP (1) o.State FROM dbo.PriorityStatusOutbox AS o
                         WHERE o.Doc = @Doc AND o.StatusCode = 'AC' AND o.State <> 'Refused'
                         ORDER BY o.OutboxId),
              AppH2 = (SELECT TOP (1) CASE WHEN o.Conclusion IN ('99', '37', '38', '39', '40', '45')
                                           THEN o.Conclusion END
                       FROM dbo.PriorityStatusOutbox AS o
                       WHERE o.Doc = @Doc AND o.StatusCode = 'H2' AND o.State <> 'Refused'
                       ORDER BY o.OutboxId DESC),
              LogConclusion = (SELECT TOP (1) g.Conclusion
                               FROM dbo.PriorityCalibrationStatusLog AS g
                               WHERE g.Doc = @Doc AND g.Conclusion IN ('99', '37', '38', '39', '40', '45')
                               ORDER BY g.Kline DESC),
              rv.OpenRevisionId,
              rv.BeforeConclusion
          FROM (SELECT 1 AS One) AS x
          OUTER APPLY (SELECT TOP (1) r.CalibrationReportRevisionId AS OpenRevisionId,
                                      r.BeforeCalibrationConclusion AS BeforeConclusion
                       FROM dbo.CalibrationReportRevision AS r
                       WHERE r.OrderDetailId = @OrderDetailId AND r.OrderDetailsItemId = @OrderDetailsItemId
                         AND r.Status = N'Open') AS rv) AS a;
GO
