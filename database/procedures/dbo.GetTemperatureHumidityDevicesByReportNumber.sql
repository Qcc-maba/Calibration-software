/*
    dbo.GetTemperatureHumidityDevicesByReportNumber                                     MBA-895
    ---------------------------------------------------------------------------------------------
    The device a report number belongs to, for "send a value from the sensor graph to a report".
    The calibrator types the report number; the report may belong to any device assigned to the
    Temperature & Humidity department, not only the one on screen (Nofar, Jira 38353).

    Returns one row per live device row with that MbaReportNumber in the Temperature & Humidity
    main category: OrderDetailsItemId, OrderWorkPlanId, OrderDetailId (the device row is the pair
    OrderDetailId + OrderDetailsItemId). The app (sensors.findReportDevice) treats 0 rows as
    "not found" and more than one as "ambiguous" - it never guesses.

    - The SQL was proposed by Sviatoslav (Jira 38727). The one change: the department is found by
      its name, not by the id 6. Ids in this database are not guaranteed to match between STAGE and
      PROD (measurement units and user roles already differ, MBA-921), and a wrong id here would
      quietly answer "not found" for every report. If the name is missing the procedure fails
      (51000) instead, so the screen shows an error rather than a wrong "not found".
    - Live means the device row and its order line are neither deleted nor cancelled, and its work
      plan is not cancelled.
      IsCancelled = 1 is a service call Priority cancelled and replaced (MBA-1073); the replacement
      row carries the number, so the cancelled one must not count as a second device.
    - Blanks around the number are ignored on both sides; an empty number returns nothing. Only
      spaces are trimmed here: the app's input already trims all whitespace from the typed number,
      and no stored number holds a tab, line break or non-breaking space (STAGE, 2026-12-09).

    Measured on STAGE 2026-12-09: 986 live T&H device rows with a report number, 951 distinct
    numbers. The repeats seen are test data ("1", "\1", "2"), so "ambiguous" is expected for them
    on STAGE.

    Read-only. Covered by database/tests/Test-GetTemperatureHumidityDevicesByReportNumber.sql.
*/
CREATE OR ALTER PROCEDURE dbo.GetTemperatureHumidityDevicesByReportNumber
    @ReportNumber NVARCHAR(100)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Number NVARCHAR(100) = NULLIF(LTRIM(RTRIM(@ReportNumber)), N'');
    IF @Number IS NULL
    BEGIN
        SELECT CAST(NULL AS INT) AS OrderDetailsItemId, CAST(NULL AS INT) AS OrderWorkPlanId,
               CAST(NULL AS INT) AS OrderDetailId WHERE 1 = 0;
        RETURN;
    END;

    /* Temperature & Humidity, by its Hebrew name. Deploy this file as UTF-8 (never sqlcmd -i without
       -f 65001) and check the literal afterwards - see the root CLAUDE.md. */
    DECLARE @CategoryId INT = (SELECT TOP (1) ID FROM dbo.MainCategories
                               WHERE LTRIM(RTRIM(MainCategoryName)) = N'טמפרטורה ולחות'
                                 AND ISNULL(IsDeleted, 0) = 0
                               ORDER BY ID);
    IF @CategoryId IS NULL
        THROW 51000, 'The Temperature & Humidity main category was not found by name.', 1;

    SELECT odi.OrderDetailsItemId,
           od.OrderWorkPlanId,
           /* OrderDetailsItemId alone is not unique (database/CLAUDE.md; STAGE has one id on two
              rows): the pair identifies the device row (review of PR #115) */
           odi.OrderDetailId
    FROM dbo.OrderDetailsItems AS odi
    JOIN dbo.OrderDetails AS od ON od.OrderDetailId = odi.OrderDetailId
    /* a cancelled work plan is a dead order, as in the other readers (review of PR #115) */
    JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
                                 AND ISNULL(wp.IsCancelled, 0) = 0
    WHERE LTRIM(RTRIM(odi.MbaReportNumber)) = @Number
      AND ISNULL(odi.IsDeleted, 0) = 0 AND ISNULL(odi.IsCancelled, 0) = 0
      AND ISNULL(od.IsDeleted, 0) = 0 AND ISNULL(od.IsCancelled, 0) = 0
      AND od.MainCategoryId = @CategoryId
    ORDER BY odi.OrderDetailsItemId, odi.OrderDetailId;
END;
GO
