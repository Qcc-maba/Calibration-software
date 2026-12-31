/*
    Tests for the order-attachment conversion objects                             MBA-930, MBA-1150
    ---------------------------------------------------------------------------------------------
    dbo.SaveOrderAttachmentConversion, dbo.GetOrderAttachmentsToConvert,
    dbo.GetOrderAttachmentDocuments, dbo.GetOrderAttachmentCounts and
    dbo.ApplyOrderAttachmentsCache, against a database where the two tables
    (dbo.CrmOrderAttachmentConversion, dbo.CrmOrderAttachmentPart) are deployed and
    dbo.CrmOrderAttachments holds at least one servable file of a live work plan.

    Needs no Priority link: the rows dbo.RefreshOrderAttachmentsCache would pull are written into
    #Ext by hand, so it runs on the local copies too.

    Anything other than 'PASS' in Result is a failure; 'SKIP' means no suitable row exists.
    Every write is inside a transaction that is rolled back. @Out is a table variable, so its
    rows survive the rollback.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(80), Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(10));

DECLARE @Ord INT, @FileNum INT, @Path NVARCHAR(200), @Wp INT;

/* A servable file of a live work plan, preferably one with no conversion yet. A copy of STAGE may
   have converted every file; then the file's conversion is cleared inside each transaction below
   (and comes back with the rollback). */
SELECT TOP (1) @Ord = a.ORD, @FileNum = a.EXTFILENUM, @Path = a.FilePath, @Wp = wp.OrderWorkPlanId
FROM dbo.CrmOrderAttachments AS a
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderSourceId = a.ORD AND ISNULL(wp.IsCancelled, 0) = 0
WHERE a.IsPathTruncated = 0
  /* one file on that order, so the counts below are this file's */
  AND (SELECT COUNT(*) FROM dbo.CrmOrderAttachments x WHERE x.ORD = a.ORD) = 1
  /* one live work plan for that order, so the counts and documents are read once */
  AND (SELECT COUNT(*) FROM dbo.OrderWorkPlans y WHERE y.OrderSourceId = a.ORD AND ISNULL(y.IsCancelled, 0) = 0) = 1
ORDER BY IIF(EXISTS (SELECT 1 FROM dbo.CrmOrderAttachmentConversion c WHERE c.ORD = a.ORD AND c.EXTFILENUM = a.EXTFILENUM), 1, 0),
         a.ORD DESC;

DECLARE @ConvBefore INT = (SELECT COUNT(*) FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum);

IF @Ord IS NULL
BEGIN
    INSERT INTO @Out VALUES (N'pick a file', N'a row', N'none', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END

DECLARE @Docs TABLE (OrderWorkPlanId INT, OrderNumber NVARCHAR(50), FileNumber INT, FileName NVARCHAR(200),
                     FileDescription NVARCHAR(200), FileStatus VARCHAR(12), FileDetail NVARCHAR(400),
                     MergedStorageKey NVARCHAR(400), PartId VARCHAR(40), PartSeq INT, PartName NVARCHAR(400),
                     PartKind VARCHAR(16), PartError NVARCHAR(400), PartStorageKey NVARCHAR(400), PartFileSize BIGINT);
DECLARE @Due TABLE (ORD INT, EXTFILENUM INT, FilePath NVARCHAR(200), FileExtension NVARCHAR(20),
                    SourceKind VARCHAR(20), Description NVARCHAR(200));
DECLARE @n INT, @s NVARCHAR(60);

BEGIN TRAN;

DELETE FROM dbo.CrmOrderAttachmentPart       WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum;

/* 1. Before any attempt: pending, and due. */
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @s = MAX(FileStatus), @n = COUNT(*) FROM @Docs;
INSERT INTO @Out VALUES (N'not tried: one row, Pending', N'1 Pending', CONCAT(@n, ' ', @s),
                         IIF(@n = 1 AND @s = 'Pending', 'PASS', 'FAIL'));

INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'not tried: due', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* 2. Converted: a body and an enclosure that failed. */
DECLARE @Parts NVARCHAR(MAX) = CONCAT(N'[{"partId":"body","seq":0,"name":"RE: test","kind":"MailBody","error":null,',
    N'"storageKey":"order-attachments/', @Ord, '/', @FileNum, N'/body.pdf","fileSize":100},',
    N'{"partId":"abc","seq":1,"name":"PO.docx","kind":"Error","error":"LibreOffice is not installed","storageKey":null,"fileSize":null}]');

EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1,
     @MergedStorageKey = N'order-attachments/x/body.pdf', @PartsJson = @Parts;

DELETE FROM @Docs;
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @n = COUNT(*) FROM @Docs WHERE FileStatus = 'Ready';
INSERT INTO @Out VALUES (N'converted: both parts listed, Ready', N'2', @n, IIF(@n = 2, 'PASS', 'FAIL'));
SELECT @s = PartError FROM @Docs WHERE PartId = 'abc';
INSERT INTO @Out VALUES (N'the failed part keeps its reason (AC #6)', N'LibreOffice is not installed', @s,
                         IIF(@s = N'LibreOffice is not installed', 'PASS', 'FAIL'));
SELECT @s = MIN(PartId) FROM @Docs WHERE PartSeq = 0;
INSERT INTO @Out VALUES (N'body first', N'body', @s, IIF(@s = 'body', 'PASS', 'FAIL'));

DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'converted: no longer due', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* 2b. It has an error part, so it is due again after @RetryErrorPartsDays: the error may have
       been the server's, e.g. LibreOffice installed since (review of PR #69). */
UPDATE dbo.CrmOrderAttachmentConversion SET AttemptedAt = DATEADD(DAY, -8, SYSUTCDATETIME())
WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000, @RetryErrorPartsDays = 7;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'error part: due again after 7 days', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

DELETE FROM dbo.CrmOrderAttachmentPart WHERE ORD = @Ord AND EXTFILENUM = @FileNum AND Kind = 'Error';
DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000, @RetryErrorPartsDays = 7;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'no error part: never due again', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* back to both parts for the steps below */
EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1,
     @MergedStorageKey = N'order-attachments/x/body.pdf', @PartsJson = @Parts;

/* 3. A later attempt cannot read the file: the parts stay served. */
EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 2,
     @Detail = N'IOException: locked';
SELECT @n = COUNT(*) FROM dbo.CrmOrderAttachmentPart WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'unreadable later: parts kept', N'2', @n, IIF(@n = 2, 'PASS', 'FAIL'));
SELECT @s = MergedStorageKey FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'unreadable later: merged key kept', N'order-attachments/x/body.pdf', @s,
                         IIF(@s = N'order-attachments/x/body.pdf', 'PASS', 'FAIL'));

/* 4. Due again only after the retry window. */
DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000, @RetryAfterHours = 6;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'unreadable: not due within 6 h', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

UPDATE dbo.CrmOrderAttachmentConversion SET AttemptedAt = DATEADD(HOUR, -7, SYSUTCDATETIME())
WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000, @RetryAfterHours = 6;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'unreadable: due after 6 h', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* 5. A file that never converted and cannot be read shows Failed with its reason. */
DELETE FROM dbo.CrmOrderAttachmentPart WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM @Docs;
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @s = CONCAT(MAX(FileStatus), ' / ', MAX(FileDetail)) FROM @Docs;
INSERT INTO @Out VALUES (N'never converted + unreadable: Failed with detail', N'Failed / IOException: locked', @s,
                         IIF(@s = N'Failed / IOException: locked', 'PASS', 'FAIL'));

/* 6. Priority re-attaches the file under a new path: due again at once. */
UPDATE dbo.CrmOrderAttachmentConversion SET Outcome = 1, AttemptedAt = SYSUTCDATETIME(), SourcePath = N'\\old\path.msg'
WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetOrderAttachmentsToConvert @BatchSize = 100000;
SELECT @n = COUNT(*) FROM @Due WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'new path in Priority: due again', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

ROLLBACK;

/* 8. ServableFiles counts only files that open now, and a re-attached file never shows the old
      document (MBA-1150). */
DECLARE @Counts TABLE (OrderWorkPlanId INT, OrderNumber NVARCHAR(50), FileCount INT, ServableFiles INT, TruncatedFiles INT);
DECLARE @WpCsv NVARCHAR(20) = CAST(@Wp AS NVARCHAR(20));
DECLARE @NewPath NVARCHAR(200) = N'\\maba-priority\Priority\Attachments\Documents\2026\12\mba1150-reattached.msg';
DECLARE @OnlyErrors NVARCHAR(MAX) = N'[{"partId":"body","seq":0,"name":"RE: test","kind":"Error","error":"bad body","storageKey":null,"fileSize":null}]';

BEGIN TRAN;

DELETE FROM dbo.CrmOrderAttachmentPart       WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
DELETE FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum;

INSERT INTO @Counts EXEC dbo.GetOrderAttachmentCounts @OrderWorkPlanIds = @WpCsv;
SELECT @s = CONCAT(FileCount, '/', ServableFiles) FROM @Counts;
INSERT INTO @Out VALUES (N'counts: not converted yet is not servable', N'1/0', @s, IIF(@s = N'1/0', 'PASS', 'FAIL'));

EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1,
     @PartsJson = @OnlyErrors;
DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetOrderAttachmentCounts @OrderWorkPlanIds = @WpCsv;
SELECT @n = ServableFiles FROM @Counts;
INSERT INTO @Out VALUES (N'counts: only error parts is not servable', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1,
     @MergedStorageKey = N'order-attachments/x/body.pdf', @PartsJson = @Parts;
DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetOrderAttachmentCounts @OrderWorkPlanIds = @WpCsv;
SELECT @n = ServableFiles FROM @Counts;
INSERT INTO @Out VALUES (N'counts: a PDF part from the current path is servable', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* Priority points the same file number at a new path. */
UPDATE dbo.CrmOrderAttachments SET FilePath = @NewPath WHERE ORD = @Ord AND EXTFILENUM = @FileNum;

DELETE FROM @Docs;
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @s = CONCAT(COUNT(*), ' ', MAX(FileStatus), ' ', ISNULL(MAX(MergedStorageKey), '-'), ' ', ISNULL(MAX(PartId), '-')) FROM @Docs;
INSERT INTO @Out VALUES (N're-attached: the old document is not shown under the new file', N'1 Pending - -', @s,
                         IIF(@s = N'1 Pending - -', 'PASS', 'FAIL'));

DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetOrderAttachmentCounts @OrderWorkPlanIds = @WpCsv;
SELECT @n = ServableFiles FROM @Counts;
INSERT INTO @Out VALUES (N're-attached: no longer counted as servable', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* The new file cannot be found: the old parts go, and it reads Failed. */
EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @NewPath, @Outcome = 3,
     @Detail = N'FileNotFoundException';
SELECT @s = CONCAT((SELECT COUNT(*) FROM dbo.CrmOrderAttachmentPart WHERE ORD = @Ord AND EXTFILENUM = @FileNum), ' ',
                   ISNULL(MergedStorageKey, '-'), ' ', ISNULL(CONVERT(VARCHAR(19), ConvertedAt, 120), '-'))
FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N're-attached and failed: old parts, key and date dropped', N'0 - -', @s,
                         IIF(@s = N'0 - -', 'PASS', 'FAIL'));

DELETE FROM @Docs;
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @s = CONCAT(MAX(FileStatus), ' / ', MAX(FileDetail)) FROM @Docs;
INSERT INTO @Out VALUES (N're-attached and failed: Failed with detail', N'Failed / FileNotFoundException', @s,
                         IIF(@s = N'Failed / FileNotFoundException', 'PASS', 'FAIL'));

/* Converted from the new path, then a later failure on that SAME path keeps the PDF. */
EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @NewPath, @Outcome = 1,
     @MergedStorageKey = N'order-attachments/x/body.pdf', @PartsJson = @Parts;
EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @NewPath, @Outcome = 2,
     @Detail = N'IOException: locked';
DELETE FROM @Docs;
INSERT INTO @Docs EXEC dbo.GetOrderAttachmentDocuments @OrderWorkPlanId = @Wp;
SELECT @s = CONCAT(COUNT(*), ' ', MAX(FileStatus), ' ', ISNULL(MAX(MergedStorageKey), '-')) FROM @Docs;
INSERT INTO @Out VALUES (N'same path, later failure: the served PDF stays', N'2 Ready order-attachments/x/body.pdf', @s,
                         IIF(@s = N'2 Ready order-attachments/x/body.pdf', 'PASS', 'FAIL'));

DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetOrderAttachmentCounts @OrderWorkPlanIds = @WpCsv;
SELECT @n = ServableFiles FROM @Counts;
INSERT INTO @Out VALUES (N'same path, later failure: still servable', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

ROLLBACK;

/* 9. Shaping the cache (dbo.ApplyOrderAttachmentsCache). #Ext is created before the transaction:
      a temp table created inside one is dropped by its rollback. Incremental on purpose: the
      test order's rows are deleted first, so it counts as new. A full rebuild would TRUNCATE the
      cache and hold a schema lock on it until the rollback, blocking the screen and the sync on a
      shared database (review of #187). */
CREATE TABLE #Ext
(
    ORD            INT           NOT NULL,
    EXTFILENUM     INT           NOT NULL,
    LINE           INT           NULL,
    FilePath       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    DescriptionRaw NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL
);
INSERT INTO #Ext (ORD, EXTFILENUM, LINE, FilePath, DescriptionRaw) VALUES
    (@Ord, 9001, 0, N'\\maba-priority\Priority\Attachments\Documents\2026\12\a.MSG', N'mail'),
    (@Ord, 9002, 0, N'K:\Agreement v1.signed by customer final', N'no extension, a long tail'),
    (@Ord, 9003, 0, N'K:\v1.2\noext', N'dot in a folder name'),
    (@Ord, 9004, 0, N'..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf', N'relative'),
    (@Ord, 9005, 0, N'\\maba-priority\Priority\Attachments\Documents\' + REPLICATE(N'x', 33) + N'.ms', N'truncated'),
    (@Ord, 9006, 0, N'P:/Tomax/Archives/DOC_N/Out/2021/PO210.pdf', N'forward slashes'),
    (@Ord, 9007, 0, N'K:\folder\file.', N'a trailing dot'),
    (2147483000, 1, 0, N'\\maba-priority\Priority\Attachments\a.msg', N'an order we do not hold');

DECLARE @Summary TABLE (A INT, B INT, C INT);

BEGIN TRAN;

DELETE FROM dbo.CrmOrderAttachments WHERE ORD = @Ord;

BEGIN TRY
    INSERT INTO @Summary EXEC dbo.ApplyOrderAttachmentsCache @IncrementalOnly = 1;
    INSERT INTO @Out VALUES (N'cache: a long tail does not fail the refresh', N'no error', N'no error', 'PASS');
END TRY
BEGIN CATCH
    INSERT INTO @Out VALUES (N'cache: a long tail does not fail the refresh', N'no error', LEFT(ERROR_MESSAGE(), 60), 'FAIL');
END CATCH

IF @@TRANCOUNT > 0
BEGIN
    SELECT @s = STRING_AGG(CONCAT(EXTFILENUM - 9000, N'=', ISNULL(FileExtension, N'-')), N' ') WITHIN GROUP (ORDER BY EXTFILENUM)
    FROM dbo.CrmOrderAttachments WHERE ORD = @Ord;
    INSERT INTO @Out VALUES (N'cache: extensions (msg, tail, folder dot, relative, cut, /, end dot)',
                             N'1=msg 2=- 3=- 4=pdf 5=- 6=pdf 7=-', @s, IIF(@s = N'1=msg 2=- 3=- 4=pdf 5=- 6=pdf 7=-', 'PASS', 'FAIL'));

    SELECT @s = STRING_AGG(CONCAT(EXTFILENUM - 9000, N'=', CAST(IsPathTruncated AS INT)), N' ') WITHIN GROUP (ORDER BY EXTFILENUM)
    FROM dbo.CrmOrderAttachments WHERE ORD = @Ord AND IsPathTruncated = 1;
    INSERT INTO @Out VALUES (N'cache: an 80-character path is truncated', N'5=1', @s, IIF(@s = N'5=1', 'PASS', 'FAIL'));

    SELECT @n = COUNT(*) FROM dbo.CrmOrderAttachments WHERE ORD = 2147483000;
    INSERT INTO @Out VALUES (N'cache: an order we do not hold is dropped', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

    SELECT @s = FilePath FROM dbo.CrmOrderAttachments WHERE ORD = @Ord AND EXTFILENUM = 9004;
    INSERT INTO @Out VALUES (N'cache: a relative path is kept as Priority wrote it', N'..\..\system\mail\...', LEFT(@s, 18) + N'...',
                             IIF(@s = N'..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf', 'PASS', 'FAIL'));
END

IF @@TRANCOUNT > 0 ROLLBACK;

DROP TABLE #Ext;

/* 7. Refusals, each in its own transaction (XACT_ABORT dooms the one it happens in). */
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1;
    ROLLBACK;
    INSERT INTO @Out VALUES (N'converted without parts is refused', N'51133', N'no error', 'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT INTO @Out VALUES (N'converted without parts is refused', N'51133', ERROR_NUMBER(), IIF(ERROR_NUMBER() = 51133, 'PASS', 'FAIL'));
END CATCH

BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.SaveOrderAttachmentConversion @ORD = @Ord, @EXTFILENUM = @FileNum, @SourcePath = @Path, @Outcome = 1,
         @PartsJson = N'[{"partId":"x","seq":0,"name":"n","kind":"Document","error":null,"storageKey":null}]';
    ROLLBACK;
    INSERT INTO @Out VALUES (N'a part with neither key nor error is refused', N'547', N'no error', 'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT INTO @Out VALUES (N'a part with neither key nor error is refused', N'547', ERROR_NUMBER(), IIF(ERROR_NUMBER() = 547, 'PASS', 'FAIL'));
END CATCH

SELECT @n = COUNT(*) FROM dbo.CrmOrderAttachmentConversion WHERE ORD = @Ord AND EXTFILENUM = @FileNum;
INSERT INTO @Out VALUES (N'rolled back: the file''s conversion is as it was', @ConvBefore, @n, IIF(@n = @ConvBefore, 'PASS', 'FAIL'));
SELECT @n = COUNT(*) FROM dbo.CrmOrderAttachments WHERE ORD = @Ord;
INSERT INTO @Out VALUES (N'rolled back: the cache is as it was', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
