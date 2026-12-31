/*
    dbo.GetCustomerAttachmentsToConvert                                                 MBA-804
    ---------------------------------------------------------------------------------------------
    The customer attachments ReportArchiveSync should convert to PDF this cycle, newest first.
    Read-only, served from dbo.CrmCustomerAttachments. The customer-level twin of
    dbo.GetOrderAttachmentsToConvert (MBA-930), with the same retry rules:

    A file is due when
      - it has never been tried, or
      - Priority now stores a different path for it (a re-attached file), or
      - its last attempt could not read the file (Outcome 2) and @RetryAfterHours have passed, or
      - its last attempt found no file (Outcome 3) and @RetryNotFoundDays have passed, or
      - it was converted with some error parts and @RetryErrorPartsDays have passed (the error may
        have been the server's, such as LibreOffice not installed yet).
    A file with Unavailable set (off the share, truncated, no path) is never due: the sync could
    not open it, and the read procedure says why.

    Size on 30/12/2026: 629 openable files on PROD, so the first run is a few batches.

    Returns the same columns as dbo.GetOrderAttachmentsToConvert, with CUST in place of ORD:
        CUST, EXTFILENUM, FilePath, FileExtension, SourceKind, Description
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.GetCustomerAttachmentsToConvert
    @BatchSize           INT = 200,
    @RetryAfterHours     INT = 6,
    @RetryNotFoundDays   INT = 7,
    @RetryErrorPartsDays INT = 7
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();

    SELECT TOP (@BatchSize)
         a.CUST
        ,a.EXTFILENUM
        ,a.FilePath
        ,a.FileExtension
        /* Same classification as dbo.GetOrderAttachmentsToConvert. */
        ,SourceKind = CASE
                        WHEN a.FileExtension = 'msg'   THEN 'OutlookMessage'
                        WHEN a.FileExtension = 'pdf'   THEN 'Pdf'
                        WHEN a.FileExtension IN ('jpeg','jpg','tif','tiff','png','bmp','gif')
                                                       THEN 'Image'
                        WHEN a.FileExtension IN ('xls','xlsx','doc','docx','rtf','htm','html','txt')
                                                       THEN 'Document'
                        ELSE 'Other'
                      END
        ,a.Description
    FROM dbo.CrmCustomerAttachments AS a
    LEFT JOIN dbo.CrmCustomerAttachmentConversion AS c
           ON c.CUST = a.CUST AND c.EXTFILENUM = a.EXTFILENUM
    WHERE a.Unavailable IS NULL
      AND a.FilePath IS NOT NULL
      AND (    c.CUST IS NULL
            OR c.SourcePath <> a.FilePath
            OR (c.Outcome = 2 AND c.AttemptedAt < DATEADD(HOUR, -@RetryAfterHours, @Now))
            OR (c.Outcome = 3 AND c.AttemptedAt < DATEADD(DAY, -@RetryNotFoundDays, @Now))
            OR (c.Outcome = 1 AND c.AttemptedAt < DATEADD(DAY, -@RetryErrorPartsDays, @Now)
                AND EXISTS (SELECT 1 FROM dbo.CrmCustomerAttachmentPart AS p
                            WHERE p.CUST = c.CUST AND p.EXTFILENUM = c.EXTFILENUM AND p.Kind = 'Error')))
    ORDER BY a.AttachedAt DESC, a.CUST, a.EXTFILENUM;
END
GO
