/*
    dbo.GetCustomerAttachmentDocuments                                                  MBA-804
    ---------------------------------------------------------------------------------------------
    What the "client remark" file button opens, on the coordinator table and on the calibrator's
    identification screen: every file on the customer's Priority form and every PDF part
    ReportArchiveSync made of it. The customer-level twin of dbo.GetOrderAttachmentDocuments
    (MBA-930), with the same columns after the first two, so the app can reuse that dialog and its
    signed-link route (with the prefix customer-attachments/ in place of order-attachments/).

    ONE ROW PER PART, newest file first, then PartSeq. A file with no parts yet still returns one
    row, with the Part* columns NULL and FileStatus saying why. One result set: Prisma's
    $queryRaw reads only the first.

    FileStatus
      Ready        Converted. Each part has either a StorageKey or an Error; list the error, never
                   hide the part.
      Pending      Not converted yet. Normal for up to a cycle (an hour) after it was attached.
      Failed       The last attempt could not read the file (FileDetail says why) and no earlier
                   conversion exists. Retried by the sync.
      Unavailable  The sync can never open it; FileDetail says why. On PROD 30/12/2026 this is most
                   customer files: 1,353 of 1,982 were attached from a user's own drive (K:\,
                   C:\Users\...) or another server, not to Priority's attachment share.

    Param:   @CustomerId INT (required)   Customers.CustomerId
    Returns: CustomerId, CustomerCode, FileNumber, FileName, FileDescription, FileStatus,
             FileDetail, MergedStorageKey, PartId, PartSeq, PartName, PartKind, PartError,
             PartStorageKey, PartFileSize, FileAttachedAt (UTC)
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.GetCustomerAttachmentDocuments
    @CustomerId INT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @MabaSource TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');

    SELECT
         c.CustomerId
        ,c.CustomerCode
        ,a.EXTFILENUM AS FileNumber
        ,FileName = CASE
                        WHEN a.FilePath IS NULL OR a.Unavailable = 'Truncated' THEN NULL
                        WHEN CHARINDEX(N'\', REVERSE(a.FilePath)) = 0 THEN a.FilePath
                        ELSE RIGHT(a.FilePath, CHARINDEX(N'\', REVERSE(a.FilePath)) - 1)
                    END
        ,a.Description AS FileDescription
        /* A conversion counts only when it was made of the path the cache holds now. After Priority
           re-attaches a file, the old one's parts are another document (review of #185). */
        ,FileStatus = CASE
                        WHEN a.Unavailable IS NOT NULL                          THEN 'Unavailable'
                        WHEN p.PartId IS NOT NULL                               THEN 'Ready'
                        WHEN cv.Outcome IN (2, 3) AND cv.SourcePath = a.FilePath THEN 'Failed'
                        ELSE 'Pending'
                      END
        ,FileDetail = CASE a.Unavailable
                        WHEN 'OffShare'
                            /* The whole path: it usually names whose computer holds the file. */
                            THEN N'Attached in Priority from ' + a.FilePath
                               + N', a user''s own drive or another server, not Priority''s attachment share, so it cannot be opened here.'
                        WHEN 'Truncated'
                            THEN N'Priority stored a truncated path for this file, so it cannot be located.'
                        WHEN 'NoPath'
                            THEN N'Priority stored no path for this file.'
                        ELSE CASE WHEN p.PartId IS NULL AND cv.Outcome IN (2, 3)
                                   AND cv.SourcePath = a.FilePath THEN cv.Detail END
                      END
        ,MergedStorageKey = CASE WHEN a.Unavailable IS NULL AND cv.SourcePath = a.FilePath
                                 THEN cv.MergedStorageKey END
        ,p.PartId
        ,p.Seq        AS PartSeq
        ,p.Name       AS PartName
        ,p.Kind       AS PartKind
        ,p.Error      AS PartError
        ,p.StorageKey AS PartStorageKey
        ,p.FileSize   AS PartFileSize
        ,a.AttachedAt AS FileAttachedAt
    FROM dbo.Customers AS c
    JOIN dbo.CrmCustomerAttachments AS a
      ON a.CUST = TRY_CAST(LTRIM(RTRIM(c.CustomerIdFromSource)) AS INT)
    LEFT JOIN dbo.CrmCustomerAttachmentConversion AS cv
           ON cv.CUST = a.CUST AND cv.EXTFILENUM = a.EXTFILENUM
    LEFT JOIN dbo.CrmCustomerAttachmentPart AS p
           ON p.CUST = a.CUST AND p.EXTFILENUM = a.EXTFILENUM
          AND a.Unavailable IS NULL
          AND cv.SourcePath = a.FilePath
    WHERE c.CustomerId = @CustomerId
      AND c.SourceId = @MabaSource
      AND ISNULL(c.IsDeleted, 0) = 0
    ORDER BY a.AttachedAt DESC, a.EXTFILENUM, p.Seq;
END
GO
