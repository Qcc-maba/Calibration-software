/*
    Seed-ReportUpdateNotificationType                                                      MBA-1030
    ---------------------------------------------------------------------------------------------
    A new calibrator notification type, 'ReportUpdateNotification' ("עדכון דוח"): the task a
    calibrator gets when Operations decides a customer's report update request
    (dbo.DecideReportUpdateRequest). The bell shows StatusDescriptionHEB as the label.

    It joins the existing rows of category 'CalibratorNotificationType' (NewOrderNotification,
    ValidatorCommentNotification, SecondSignatureNotification, ...). Like them it is matched by
    StatusDescriptionENG - their Code is empty - and never by id: ids are IDENTITY and differ
    between STAGE and PROD.

    Run BEFORE dbo.DecideReportUpdateRequest is used; it refuses with 52037 until this row exists.

    Stops, changing nothing, when the category is missing or the row exists with another Hebrew
    label ('Differs').

    ENCODING: holds a Hebrew literal and must stay UTF-8 with BOM. Run it with a client that reads
    it as UTF-8 (Invoke-CalibratorStageSqlFile.ps1 does; sqlcmd needs -f 65001). The script checks
    the first letter and reads the label back after inserting, so a mangled run cannot pass.

    Idempotent: a second run inserts nothing. @Apply = 0 (default) reports; @Apply = 1 inserts.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

DECLARE @ENG NVARCHAR(255) = N'ReportUpdateNotification',
        @HEB NVARCHAR(255) = N'עדכון דוח';

/* U+05E2 (ayin), the first letter of the label: proof the file was read as UTF-8 */
IF LEFT(@HEB, 1) <> NCHAR(0x05E2)
    THROW 51000, 'Stopped, nothing changed: the Hebrew label was not read as UTF-8 (run with -f 65001).', 1;

DECLARE @CategoryId INT = (SELECT StatusCategoryId FROM dbo.StatusesCategories
                           WHERE StatusDescriptionENG = N'CalibratorNotificationType');
IF @CategoryId IS NULL
    THROW 51000, 'Stopped, nothing changed: status category CalibratorNotificationType does not exist.', 1;

DECLARE @StatusId INT, @StoredHEB NVARCHAR(255);
SELECT TOP (1) @StatusId = StatusId, @StoredHEB = StatusDescriptionHEB
FROM dbo.Statuses
WHERE StatusCategoryId = @CategoryId AND StatusDescriptionENG = @ENG
ORDER BY StatusId;

DECLARE @Action NVARCHAR(10) =
    CASE WHEN @StatusId IS NULL THEN N'Insert'
         WHEN @StoredHEB = @HEB COLLATE Latin1_General_100_BIN2 THEN N'Same'
         ELSE N'Differs' END;

IF @Action = N'Differs'
    THROW 51000, 'Stopped, nothing changed: ReportUpdateNotification exists with a different Hebrew label.', 1;

IF @Apply = 1 AND @Action = N'Insert'
BEGIN
    BEGIN TRANSACTION;

    INSERT dbo.Statuses (StatusCategoryId, Code, StatusDescriptionENG, StatusDescriptionHEB)
    VALUES (@CategoryId, N'', @ENG, @HEB);   /* Code empty, like the rest of the category */
    SET @StatusId = SCOPE_IDENTITY();

    IF NOT EXISTS (SELECT 1 FROM dbo.Statuses
                   WHERE StatusId = @StatusId
                     AND StatusDescriptionHEB = @HEB COLLATE Latin1_General_100_BIN2)
        THROW 51000, 'Rolled back: the stored label is not the expected text.', 1;

    COMMIT TRANSACTION;
END;

SELECT Applied = @Apply, Action = @Action, CategoryId = @CategoryId, StatusId = @StatusId,
       StatusDescriptionENG = @ENG, StatusDescriptionHEB = @HEB;
GO
