/*
    dbo.fnReportNumberWithUpdate                                                        MBA-1030
    ---------------------------------------------------------------------------------------------
    The number an updated report is issued under: the original number followed by u<level>.
    2611011/72 with level 1 is 2611011/72u1; level 0 (the original) is the number unchanged.

    The suffix is not stored on the report row - OrderDetailsItems.MbaReportNumber is Priority's and
    the hourly sync rewrites it - so every reader that shows an updated report's number builds it
    here, and they cannot disagree. Priority's own field for it (MBA_UPDTRPORTNUM, sent as
    PriorityStatusOutbox.UpdateReportNumber) is 16 characters; numbers in use are 8-12.
*/
CREATE OR ALTER FUNCTION dbo.fnReportNumberWithUpdate
(
    @BaseNumber  NVARCHAR(100),
    @UpdateLevel INT
)
RETURNS NVARCHAR(110)
WITH SCHEMABINDING
AS
BEGIN
    RETURN CASE
               WHEN @BaseNumber IS NULL THEN NULL
               WHEN ISNULL(@UpdateLevel, 0) <= 0 THEN @BaseNumber
               ELSE CONCAT(@BaseNumber, N'u', @UpdateLevel)
           END;
END
GO
