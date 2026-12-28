/*
    dbo.fnCalibrationConclusion                                                          MBA-1074
    ---------------------------------------------------------------------------------------------
    The result of one calibration (an order line), as Priority's conclusion code - 99 met,
    37 did not meet, 38 calibration waiver, 39 cannot be determined, 40 use according to the
    results report, 45 multiple conclusions - or NULL when nothing records one. The customer portal
    and calibration history show it (Lilach, MBA-1074 39396: every conclusion must reach the portal).

    Taken from, in order:
      1. OrderDetailsItems.CalibrationConclusion - saved by the app with the report it generated.
      2. Priority's calibration log (dbo.PriorityCalibrationStatusLog.Conclusion, mirrored hourly):
         the latest step of the Doc that carries a conclusion. This is where a MABA 2000 calibration's
         result lives: on PROD, 6,935 of 6,949 lines created in the six months to 2026-12-28 that the
         app did not open have no device status at all, while 119,263 of 123,598 GR steps in
         Priority carry a conclusion.
      3. The device status, for an app line generated before MBA-1074 (same mapping as
         dbo.RecordPriorityStatusEvent; by status name, the ids differ between STAGE and PROD).

    Inline, so a list of thousands of devices stays one plan: use with OUTER APPLY and pass the
    line's own columns.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER FUNCTION dbo.fnCalibrationConclusion
(
    @Doc                   INT,
    @CalibrationConclusion VARCHAR(2),
    @CalibrationStatusId   INT
)
RETURNS TABLE
AS
RETURN
    SELECT CalibrationConclusion = CAST(COALESCE(
               @CalibrationConclusion,
               (SELECT TOP (1) g.Conclusion
                FROM dbo.PriorityCalibrationStatusLog AS g
                WHERE g.Doc = @Doc AND g.Conclusion IN ('99', '37', '38', '39', '40', '45')
                ORDER BY g.Kline DESC),
               (SELECT CASE s.StatusDescriptionENG
                           WHEN 'TestedMetTheStandard'          THEN '99'
                           WHEN 'TestedDidn''tMeetTheStandards' THEN '37'
                           WHEN 'CannotBeDetermined'            THEN '39'
                       END
                FROM dbo.Statuses AS s
                WHERE s.StatusId = @CalibrationStatusId)) AS VARCHAR(2));
GO
