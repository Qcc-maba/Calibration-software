/*
    dbo.fnCalibrationConclusion                                                          MBA-1074
    ---------------------------------------------------------------------------------------------
    The result of one calibration (an order line), as Priority's conclusion code - 99 met,
    37 did not meet, 38 calibration waiver, 39 cannot be determined, 40 use according to the
    results report, 45 multiple conclusions - or NULL when nothing records one. The customer portal
    and calibration history show it (Lilach, MBA-1074 39396: every conclusion must reach the portal).

    Only an ISSUED result counts, never a draft (review of PR #175):
      - the verdict the app saved (OrderDetailsItems.CalibrationConclusion) is written when the PDF
        is generated, before the signatures, and a rejected report is generated again; it counts
        once the report is signed (RemarksLockedDate, set by the app's Send - dbo.SetCalibrationRemarksLock);
      - while a correction is open (dbo.CalibrationReportRevision, Open) the customer still holds the
        issued report: its verdict is the revision's BeforeCalibrationConclusion.

    Taken from, in order:
      1. The app's issued verdict (above) - when the app owns the calibration: it has an accepted AC
         in dbo.PriorityStatusOutbox. For a Doc MABA 2000 owns, dbo.RecordPriorityStatusEvent refuses
         the app's steps, but generating a report in the app still saves a verdict; Priority's is the
         official one there (review of PR #175).
      2. Priority's calibration log (dbo.PriorityCalibrationStatusLog.Conclusion, mirrored hourly):
         the latest step of the Doc that carries a conclusion. This is where a MABA 2000 calibration's
         result lives: on PROD, 6,935 of 6,949 lines created in the six months to 2026-12-28 that the
         app did not open have no device status at all, while 119,263 of 123,598 GR steps in
         Priority carry a conclusion.
      3. The app's issued verdict without an AC - a calibration done while the write mode was Off
         records no AC, and sends nothing to Priority either.
      4. The device status, for an app line generated before MBA-1074 (same mapping as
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
    SELECT CalibrationConclusion = CAST(COALESCE(
               CASE WHEN a.IsAppOwned = 1 THEN a.Issued END,
               (SELECT TOP (1) g.Conclusion
                FROM dbo.PriorityCalibrationStatusLog AS g
                WHERE g.Doc = @Doc AND g.Conclusion IN ('99', '37', '38', '39', '40', '45')
                ORDER BY g.Kline DESC),
               a.Issued,
               (SELECT CASE s.StatusDescriptionENG
                           WHEN 'TestedMetTheStandard'          THEN '99'
                           WHEN 'TestedDidn''tMeetTheStandards' THEN '37'
                           WHEN 'CannotBeDetermined'            THEN '39'
                       END
                FROM dbo.Statuses AS s
                WHERE s.StatusId = @CalibrationStatusId)) AS VARCHAR(2))
    FROM (SELECT
              IsAppOwned = CASE WHEN EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS o
                                             WHERE o.Doc = @Doc AND o.StatusCode = 'AC' AND o.State <> 'Refused')
                                THEN 1 ELSE 0 END,
              Issued = COALESCE(
                  CASE WHEN @RemarksLockedDate IS NOT NULL THEN @CalibrationConclusion END,
                  (SELECT TOP (1) rv.BeforeCalibrationConclusion
                   FROM dbo.CalibrationReportRevision AS rv
                   WHERE rv.OrderDetailId = @OrderDetailId AND rv.OrderDetailsItemId = @OrderDetailsItemId
                     AND rv.Status = N'Open'))) AS a;
GO
