SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
/*
    dbo.fnReportManualReadings                                                       MBA-634
    ---------------------------------------------------------------------------------------------
    The manual readings behind a device's report (criterion 14 of MBA-1012, for a manual calibration):
    the device's readings in dbo.CalibrationManualReadings, not deleted, inside one of the cycle windows
    its Send froze in dbo.CalibrationReportSampleLinks.Windows ([{"fromUtc","toUtc"}, ...]). Nothing until
    the report is sent (no windows frozen yet). A reading copied after the Send is included as soon as it
    is here, as a logger's late samples are.
*/
CREATE OR ALTER FUNCTION dbo.fnReportManualReadings (@OrderDetailsItemId INT)
RETURNS TABLE
AS
RETURN
    SELECT r.ReadingId, r.OrderDetailsItemId, r.MasterMabaId, r.Channel, r.PointName, r.ReadingTimeLocal,
           r.ReadingTimeUtc, r.RawValue, r.Value, r.Correction, r.Units, l.MbaReportNumber
    FROM dbo.CalibrationReportSampleLinks AS l
    JOIN dbo.CalibrationManualReadings AS r
      ON r.OrderDetailsItemId = l.OrderDetailsItemId AND r.IsDeleted = 0
    WHERE l.OrderDetailsItemId = @OrderDetailsItemId
      AND ISJSON(l.Windows) = 1
      AND EXISTS (
          SELECT 1
          FROM OPENJSON(l.Windows) WITH (fromUtc NVARCHAR(40) '$.fromUtc', toUtc NVARCHAR(40) '$.toUtc') AS w
          WHERE r.ReadingTimeUtc >= TRY_CONVERT(DATETIME2(3), REPLACE(w.fromUtc, N'Z', N''), 126)
            AND r.ReadingTimeUtc <= TRY_CONVERT(DATETIME2(3), REPLACE(w.toUtc, N'Z', N''), 126)
      );
GO
