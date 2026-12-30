/*
    Relabel-DeliveredDeviceStatus                                                      MBA-918
    ---------------------------------------------------------------------------------------------
    The device status Delivered (category CalibrationStatuses) reads "נמסר ללקוח" instead of "נשלח".

    Agreed on 2026-12-28 (MBA-918 39412): Priority keeps "נשלח" for its service call - that is
    Priority's standard status (Lilach) - and the last step of a device's status in our system is
    "delivered to the customer" (Idan). This changes our label only; nothing is written to Priority,
    and the order status Sent (category 9) is a different row and keeps "נשלח".

    The row is found by its English name and category, never by id (the ids differ between STAGE
    and PROD). The app maps the portal's Hebrew text back to a status code; it accepts both labels,
    so the order of deploying this and the app does not matter.

        @Apply = 0 : dry run (default). Shows the row and what it would become.
        @Apply = 1 : writes. A second run reports 0 rows to change.

    Run with sqlcmd -f 65001 (or the local runner, which sends the file as UTF-8): the label is
    Hebrew, and sqlcmd -i without -f 65001 stores it as question marks.
*/
SET NOCOUNT ON;

DECLARE @Apply BIT = 0;

DECLARE @NewLabel NVARCHAR(100) = N'נמסר ללקוח';

SELECT s.StatusId, s.StatusDescriptionENG, CurrentLabel = s.StatusDescriptionHEB, NewLabel = @NewLabel,
       ToChange = CASE WHEN s.StatusDescriptionHEB = @NewLabel THEN 0 ELSE 1 END
FROM dbo.Statuses AS s
JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = s.StatusCategoryId
WHERE s.StatusDescriptionENG = 'Delivered' AND sc.StatusDescriptionENG = 'CalibrationStatuses';

IF @@ROWCOUNT <> 1
    THROW 51000, 'Expected exactly one Delivered row in CalibrationStatuses.', 1;

IF @Apply = 1
BEGIN
    UPDATE s
    SET s.StatusDescriptionHEB = @NewLabel
    FROM dbo.Statuses AS s
    JOIN dbo.StatusesCategories AS sc ON sc.StatusCategoryId = s.StatusCategoryId
    WHERE s.StatusDescriptionENG = 'Delivered' AND sc.StatusDescriptionENG = 'CalibrationStatuses'
      AND s.StatusDescriptionHEB <> @NewLabel;

    SELECT RowsChanged = @@ROWCOUNT;
END
