/*
    Tests for the customer files and client remark objects                                  MBA-804
    ---------------------------------------------------------------------------------------------
    dbo.ApplyCustomerAttachmentsCache, dbo.GetCustomerAttachmentsToConvert,
    dbo.SaveCustomerAttachmentConversion, dbo.GetCustomerAttachmentCounts,
    dbo.GetCustomerAttachmentDocuments, dbo.ApplyCustomerInstructionsCache and
    dbo.GetCustomerRemarksForCustomers.

    Needs no Priority link: the rows the two Refresh procedures would pull are written into their
    temp tables by hand, so it runs on the local copies too. The Refresh procedures themselves
    (the OPENQUERY part) are checked on STAGE after deploy.

    Uses two MABA customers that already have a CustomerRemarks row (to see the fallback), picked
    from the data, so it runs on any copy. Anything other than 'PASS' in Result is a failure;
    'SKIP' means no suitable customer exists. Every write is inside one transaction that is rolled
    back; @Out is a table variable, so its rows survive the rollback.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(120), Actual NVARCHAR(120), Result NVARCHAR(10));

DECLARE @Maba TINYINT = (SELECT SourceId FROM dbo.Source WHERE SourceName = N'MABA');
DECLARE @C1 INT, @Cust1 INT, @C2 INT, @Cust2 INT, @C3 INT;
DECLARE @NotHeld INT = 2147483000;   /* a CUST no customer of ours has */

/* Two live MABA customers with a numeric Priority key and a remark of their own. */
SELECT TOP (1) @C1 = c.CustomerId, @Cust1 = TRY_CAST(c.CustomerIdFromSource AS INT)
FROM dbo.Customers AS c
WHERE c.SourceId = @Maba AND ISNULL(c.IsDeleted, 0) = 0 AND TRY_CAST(c.CustomerIdFromSource AS INT) IS NOT NULL
  AND EXISTS (SELECT 1 FROM dbo.CustomerRemarks r WHERE r.CustomerId = c.CustomerId AND ISNULL(r.IsDeleted, 0) = 0
              AND NULLIF(LTRIM(RTRIM(r.CustomerRemark)), N'') IS NOT NULL)
ORDER BY c.CustomerId;

SELECT TOP (1) @C2 = c.CustomerId, @Cust2 = TRY_CAST(c.CustomerIdFromSource AS INT)
FROM dbo.Customers AS c
WHERE c.SourceId = @Maba AND ISNULL(c.IsDeleted, 0) = 0 AND TRY_CAST(c.CustomerIdFromSource AS INT) IS NOT NULL
  AND c.CustomerId > @C1
  AND EXISTS (SELECT 1 FROM dbo.CustomerRemarks r WHERE r.CustomerId = c.CustomerId AND ISNULL(r.IsDeleted, 0) = 0
              AND NULLIF(LTRIM(RTRIM(r.CustomerRemark)), N'') IS NOT NULL)
ORDER BY c.CustomerId;

/* A third with no remark of its own, for "absent = nothing". */
SELECT TOP (1) @C3 = c.CustomerId
FROM dbo.Customers AS c
WHERE c.SourceId = @Maba AND ISNULL(c.IsDeleted, 0) = 0 AND TRY_CAST(c.CustomerIdFromSource AS INT) IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.CustomerRemarks r WHERE r.CustomerId = c.CustomerId
                  AND NULLIF(LTRIM(RTRIM(r.CustomerRemark)), N'') IS NOT NULL)
ORDER BY c.CustomerId;

IF @C1 IS NULL OR @C2 IS NULL OR @C3 IS NULL
BEGIN
    INSERT INTO @Out VALUES (N'pick customers', N'three MABA customers', N'not found', N'SKIP');
    SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
    RETURN;
END

DECLARE @CsvAll NVARCHAR(100) = CONCAT(@C1, N',', @C2, N',', @C3);
DECLARE @n INT, @s NVARCHAR(400), @s2 NVARCHAR(400);
DECLARE @Root NVARCHAR(60) = N'\\maba-priority\Priority\Attachments\Documents\';
/* 100 characters under the share: the length at which Priority's varchar(100) cut the name. */
DECLARE @Cut NVARCHAR(200) = LEFT(@Root + N'2025\01\' + REPLICATE(N'x', 200), 100);

CREATE TABLE #CustExt
(
    CUST           INT           NOT NULL,
    EXTFILENUM     INT           NOT NULL,
    FilePath       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    DescriptionRaw NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    CURDATE        INT           NULL
);

INSERT INTO #CustExt (CUST, EXTFILENUM, FilePath, DescriptionRaw, CURDATE) VALUES
    (@Cust1, 1001, @Root + N'2025\01\contract.msg',                      N'5202 הזוח רקס', 19500000),
    (@Cust1, 1002, N'K:/תירוביצה הירפסה/חוקלל/agreement.pdf',             N'םכסה',           17000000),
    /* The newest file has a HIGHER number than 1001, so "newest first" cannot pass by sorting on
       the file number (review of #185). */
    (@Cust1, 1003, N'//maba-priority/Priority/Attachments/Documents/2024/02/po.PDF', N'הנמזה', 20100000),
    (@Cust1, 1004, N'',                                                   N'ריר',            0),
    (@Cust1, 1005, @Cut,                                                  N'ךותח',           19100000),
    (@Cust1, 1006, N'\\maba-priority\Priority\AttachmentsOld\old.msg',    N'ןשי',            16000000),
    /* A dot but no extension: its 29-character tail must not fail the refresh. */
    (@Cust1, 1007, @Root + N'2025\06\Agreement v1.signed by customer final', N'םותח',       19200000),
    (@Cust2, 2001, @Root + N'2026\03\quality.msg',                        N'תוכיא םכסה',     20000000),
    (@NotHeld, 1, @Root + N'2026\01\someone-else.msg',                    N'רחא',            20000000);

/* Seq keeps the order the procedure returned the rows in. */
DECLARE @Docs TABLE (Seq INT IDENTITY, CustomerId INT, CustomerCode NVARCHAR(50), FileNumber INT, FileName NVARCHAR(200),
                     FileDescription NVARCHAR(200), FileStatus VARCHAR(12), FileDetail NVARCHAR(600),
                     MergedStorageKey NVARCHAR(400), PartId VARCHAR(40), PartSeq INT, PartName NVARCHAR(400),
                     PartKind VARCHAR(16), PartError NVARCHAR(400), PartStorageKey NVARCHAR(400),
                     PartFileSize BIGINT, FileAttachedAt DATETIME2(0));
DECLARE @Due TABLE (CUST INT, EXTFILENUM INT, FilePath NVARCHAR(200), FileExtension NVARCHAR(20),
                    SourceKind VARCHAR(20), Description NVARCHAR(200));
DECLARE @Counts TABLE (CustomerId INT, CustomerCode NVARCHAR(50), FileCount INT, ServableFiles INT, UnavailableFiles INT);
DECLARE @Remarks TABLE (CustomerId INT, RemarkText NVARCHAR(MAX), RemarkSource VARCHAR(30));
DECLARE @Summary TABLE (A INT, B INT, C INT, D INT);
DECLARE @Summary3 TABLE (A INT, B INT, C INT);

/* Created before the transaction: a temp table created inside one is dropped by its rollback, and
   the refusal tests below still need these. */
CREATE TABLE #InstrFp (CUST INT NOT NULL PRIMARY KEY, LineCount INT NOT NULL, ByteCount BIGINT NOT NULL, [Checksum] INT NOT NULL);
CREATE TABLE #InstrLines (CUST INT NOT NULL, TEXTLINE INT NULL, TEXTORD INT NULL, [TEXT] NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL);

BEGIN TRAN;

/* ── 1. Shaping the cache ─────────────────────────────────────────────────────────────── */
INSERT INTO @Summary EXEC dbo.ApplyCustomerAttachmentsCache;

SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'cache: every file of the customer, openable or not', N'7', @n, IIF(@n = 7, 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @NotHeld;
INSERT INTO @Out VALUES (N'cache: a customer we do not hold is dropped', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

SELECT @s = STRING_AGG(CONCAT(EXTFILENUM, N'=', ISNULL(Unavailable, 'ok')), N' ') WITHIN GROUP (ORDER BY EXTFILENUM)
FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'cache: share / drive / slashes / no path / cut / look-alike folder',
                         N'1001=ok 1002=OffShare 1003=ok 1004=NoPath 1005=Truncated 1006=OffShare 1007=ok', @s,
                         IIF(@s = N'1001=ok 1002=OffShare 1003=ok 1004=NoPath 1005=Truncated 1006=OffShare 1007=ok', 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1007 AND FileExtension IS NULL;
INSERT INTO @Out VALUES (N'cache: a dot with a long tail is no extension, and does not fail', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

SELECT @s = CONCAT(FileExtension, N' ', LEFT(FilePath, 46)) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1003;
INSERT INTO @Out VALUES (N'cache: forward slashes normalised, extension lower case',
                         N'pdf \\maba-priority\Priority\Attachments\Documents', @s,
                         IIF(@s = N'pdf \\maba-priority\Priority\Attachments\Documents', 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND Unavailable IS NOT NULL AND FileExtension IS NOT NULL;
INSERT INTO @Out VALUES (N'cache: no extension on a file the sync may not open', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1001 AND AttachedAt IS NOT NULL AND Description IS NOT NULL;
INSERT INTO @Out VALUES (N'cache: date and description carried', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* A second run with the same rows changes nothing. */
UPDATE dbo.CrmCustomerAttachments SET FetchedAt = '2000-01-01' WHERE CUST IN (@Cust1, @Cust2);
DELETE FROM @Summary;
INSERT INTO @Summary EXEC dbo.ApplyCustomerAttachmentsCache;
SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST IN (@Cust1, @Cust2) AND FetchedAt > '2000-01-01';
INSERT INTO @Out VALUES (N'cache: a second run rewrites nothing', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* A file Priority removed goes. */
DELETE FROM #CustExt WHERE CUST = @Cust1 AND EXTFILENUM = 1004;
DELETE FROM @Summary;
INSERT INTO @Summary EXEC dbo.ApplyCustomerAttachmentsCache;
SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'cache: a file removed in Priority leaves the cache', N'6', @n, IIF(@n = 6, 'PASS', 'FAIL'));

/* ── 2. What the sync converts ────────────────────────────────────────────────────────── */
INSERT INTO @Due EXEC dbo.GetCustomerAttachmentsToConvert @BatchSize = 100000;
SELECT @s = STRING_AGG(CONCAT(EXTFILENUM, N':', SourceKind), N' ') WITHIN GROUP (ORDER BY EXTFILENUM)
FROM @Due WHERE CUST IN (@Cust1, @Cust2);
INSERT INTO @Out VALUES (N'due: only the openable files', N'1001:OutlookMessage 1003:Pdf 1007:Other 2001:OutlookMessage', @s,
                         IIF(@s = N'1001:OutlookMessage 1003:Pdf 1007:Other 2001:OutlookMessage', 'PASS', 'FAIL'));

DECLARE @Path1001 NVARCHAR(200) = (SELECT FilePath FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1001);
DECLARE @Path1003 NVARCHAR(200) = (SELECT FilePath FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1003);
DECLARE @Parts NVARCHAR(MAX) = CONCAT(N'[{"partId":"body","seq":0,"name":"RE: contract","kind":"MailBody","error":null,',
    N'"storageKey":"customer-attachments/', @Cust1, N'/1001/body.pdf","fileSize":100},',
    N'{"partId":"abc","seq":1,"name":"contract.docx","kind":"Error","error":"LibreOffice is not installed","storageKey":null,"fileSize":null}]');

EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1001, @SourcePath = @Path1001, @Outcome = 1,
     @MergedStorageKey = NULL, @PartsJson = @Parts;
EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1003, @SourcePath = @Path1003, @Outcome = 2,
     @Detail = N'IOException: the file is locked';

DELETE FROM @Due;
INSERT INTO @Due EXEC dbo.GetCustomerAttachmentsToConvert @BatchSize = 100000;
SELECT @n = COUNT(*) FROM @Due WHERE CUST = @Cust1 AND EXTFILENUM IN (1001, 1003);
INSERT INTO @Out VALUES (N'due: converted and just-failed files wait', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* ── 3. The dialog ────────────────────────────────────────────────────────────────────── */
INSERT INTO @Docs (CustomerId, CustomerCode, FileNumber, FileName, FileDescription, FileStatus, FileDetail,
                   MergedStorageKey, PartId, PartSeq, PartName, PartKind, PartError, PartStorageKey,
                   PartFileSize, FileAttachedAt)
EXEC dbo.GetCustomerAttachmentDocuments @CustomerId = @C1;

SELECT @s = STRING_AGG(CONCAT(FileNumber, N':', FileStatus), N' ') WITHIN GROUP (ORDER BY FileNumber, PartSeq)
FROM @Docs;
INSERT INTO @Out VALUES (N'dialog: one row per part, every file listed',
                         N'1001:Ready 1001:Ready 1002:Unavailable 1003:Failed 1005:Unavailable 1006:Unavailable 1007:Pending', @s,
                         IIF(@s = N'1001:Ready 1001:Ready 1002:Unavailable 1003:Failed 1005:Unavailable 1006:Unavailable 1007:Pending', 'PASS', 'FAIL'));

SELECT @s = PartError FROM @Docs WHERE PartId = 'abc';
INSERT INTO @Out VALUES (N'dialog: a failed part keeps its reason', N'LibreOffice is not installed', @s,
                         IIF(@s = N'LibreOffice is not installed', 'PASS', 'FAIL'));

SELECT @s = FileDetail FROM @Docs WHERE FileNumber = 1003;
INSERT INTO @Out VALUES (N'dialog: a failed file says why', N'IOException: the file is locked', @s,
                         IIF(@s = N'IOException: the file is locked', 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM @Docs WHERE FileNumber = 1002 AND FileDetail LIKE N'%K:\%' AND FileName = N'agreement.pdf';
INSERT INTO @Out VALUES (N'dialog: an off-share file names where it is', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* File order as returned, by AttachedAt: 1003 (2026), 1001, 1007, 1005, 1002, 1006. */
SELECT @s = STRING_AGG(CAST(f.FileNumber AS NVARCHAR(10)), N' ') WITHIN GROUP (ORDER BY f.FirstSeq)
FROM (SELECT FileNumber, FirstSeq = MIN(Seq) FROM @Docs GROUP BY FileNumber) AS f;
INSERT INTO @Out VALUES (N'dialog: newest file first, not by number', N'1003 1001 1007 1005 1002 1006', @s,
                         IIF(@s = N'1003 1001 1007 1005 1002 1006', 'PASS', 'FAIL'));

DELETE FROM @Docs;
INSERT INTO @Docs (CustomerId, CustomerCode, FileNumber, FileName, FileDescription, FileStatus, FileDetail,
                   MergedStorageKey, PartId, PartSeq, PartName, PartKind, PartError, PartStorageKey,
                   PartFileSize, FileAttachedAt)
EXEC dbo.GetCustomerAttachmentDocuments @CustomerId = @C3;
SELECT @n = COUNT(*) FROM @Docs;
INSERT INTO @Out VALUES (N'dialog: a customer with no files returns nothing', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* ── 4. The grid's file button ────────────────────────────────────────────────────────── */
INSERT INTO @Counts EXEC dbo.GetCustomerAttachmentCounts @CustomerIds = @CsvAll;
SELECT @s = STRING_AGG(CONCAT(IIF(CustomerId = @C1, N'C1', N'C2'), N'=', FileCount, N'/', ServableFiles, N'/', UnavailableFiles), N' ')
            WITHIN GROUP (ORDER BY CustomerId)
FROM @Counts;
/* Servable = opens now: only 1001. 1003 failed, 1007 and 2001 wait for their first conversion. */
INSERT INTO @Out VALUES (N'counts: files / servable / unavailable, C3 absent', N'C1=6/1/3 C2=1/0/0', @s,
                         IIF(@s = N'C1=6/1/3 C2=1/0/0', 'PASS', 'FAIL'));

DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetCustomerAttachmentCounts @CustomerIds = N',';
SELECT @n = COUNT(*) FROM @Counts;
INSERT INTO @Out VALUES (N'counts: an empty list asks for nobody', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* ── 4b. Priority re-attaches 1001 under a new path (review of #185) ──────────────────── */
UPDATE #CustExt SET FilePath = @Root + N'2026\04\contract-v2.msg' WHERE CUST = @Cust1 AND EXTFILENUM = 1001;
DELETE FROM @Summary;
INSERT INTO @Summary EXEC dbo.ApplyCustomerAttachmentsCache;

DELETE FROM @Docs;
INSERT INTO @Docs (CustomerId, CustomerCode, FileNumber, FileName, FileDescription, FileStatus, FileDetail,
                   MergedStorageKey, PartId, PartSeq, PartName, PartKind, PartError, PartStorageKey,
                   PartFileSize, FileAttachedAt)
EXEC dbo.GetCustomerAttachmentDocuments @CustomerId = @C1;
SELECT @s = CONCAT(COUNT(*), N' ', MAX(FileStatus), N' ', COUNT(PartStorageKey), N' ', COUNT(MergedStorageKey))
FROM @Docs WHERE FileNumber = 1001;
INSERT INTO @Out VALUES (N're-attached: the old document is not shown under the new file', N'1 Pending 0 0', @s,
                         IIF(@s = N'1 Pending 0 0', 'PASS', 'FAIL'));

DELETE FROM @Counts;
INSERT INTO @Counts EXEC dbo.GetCustomerAttachmentCounts @CustomerIds = @CsvAll;
SELECT @n = ServableFiles FROM @Counts WHERE CustomerId = @C1;
INSERT INTO @Out VALUES (N're-attached: no longer counted as opening', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

/* The new file cannot be read: the old parts go, it reads Failed with the reason. */
DECLARE @Path1001v2 NVARCHAR(200) = (SELECT FilePath FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1001);
EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1001, @SourcePath = @Path1001v2, @Outcome = 3,
     @Detail = N'not found';
SELECT @s = CONCAT((SELECT COUNT(*) FROM dbo.CrmCustomerAttachmentPart WHERE CUST = @Cust1 AND EXTFILENUM = 1001), N' ',
                   (SELECT COUNT(MergedStorageKey) FROM dbo.CrmCustomerAttachmentConversion WHERE CUST = @Cust1 AND EXTFILENUM = 1001));
DELETE FROM @Docs;
INSERT INTO @Docs (CustomerId, CustomerCode, FileNumber, FileName, FileDescription, FileStatus, FileDetail,
                   MergedStorageKey, PartId, PartSeq, PartName, PartKind, PartError, PartStorageKey,
                   PartFileSize, FileAttachedAt)
EXEC dbo.GetCustomerAttachmentDocuments @CustomerId = @C1;
SELECT @s = CONCAT(@s, N' ', MAX(FileStatus)) FROM @Docs WHERE FileNumber = 1001;
INSERT INTO @Out VALUES (N're-attached and failed: old parts dropped, Failed', N'0 0 Failed', @s,
                         IIF(@s = N'0 0 Failed', 'PASS', 'FAIL'));

/* A failure on the SAME path still keeps an earlier success (unchanged rule). */
DECLARE @Path1003b NVARCHAR(200) = (SELECT FilePath FROM dbo.CrmCustomerAttachments WHERE CUST = @Cust1 AND EXTFILENUM = 1003);
EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1003, @SourcePath = @Path1003b, @Outcome = 1,
     @PartsJson = N'[{"partId":"po","seq":0,"name":"po.pdf","kind":"Document","error":null,"storageKey":"customer-attachments/1/1003/po.pdf","fileSize":5}]';
EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1003, @SourcePath = @Path1003b, @Outcome = 2,
     @Detail = N'locked';
SELECT @n = COUNT(*) FROM dbo.CrmCustomerAttachmentPart WHERE CUST = @Cust1 AND EXTFILENUM = 1003;
INSERT INTO @Out VALUES (N'same path, later failure: the served PDF stays', N'1', @n, IIF(@n = 1, 'PASS', 'FAIL'));

/* ── 5. The remark text ───────────────────────────────────────────────────────────────── */
/* Priority stores every line reversed; REVERSE here plays Priority. Lines 2 and 3 are one sentence
   wrapped at a word boundary with the space dropped, as Priority does. */
INSERT INTO #InstrFp VALUES (@Cust1, 4, 120, 11), (@NotHeld, 1, 10, 1);
INSERT INTO #InstrLines VALUES
    (@Cust1, 1, 0, REVERSE(N'<html><style> p,div,li {color:red} </style>')),
    (@Cust1, 2, 0, REVERSE(N'<p>דוחות כיול')),
    (@Cust1, 3, 0, REVERSE(N'באנגלית בלבד</p><p>calibrate &amp; report</p>')),
    (@Cust1, 4, 0, REVERSE(N'</html>')),
    (@NotHeld, 1, 0, REVERSE(N'<p>not ours</p>'));

INSERT INTO @Summary3 EXEC dbo.ApplyCustomerInstructionsCache;

SELECT @s = InstructionsText FROM dbo.CrmCustomerInstructions WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'instructions: reversed, joined, stripped', N'דוחות כיול באנגלית בלבד | calibrate & report', @s,
                         IIF(@s = N'דוחות כיול באנגלית בלבד | calibrate & report', 'PASS', 'FAIL'));

SELECT @s = CAST(DECOMPRESS(InstructionsZ) AS NVARCHAR(MAX)) FROM dbo.CrmCustomerInstructions WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'instructions: HTML kept', N'<html><style>...', LEFT(@s, 40), IIF(@s LIKE N'<html><style>%', 'PASS', 'FAIL'));

SELECT @n = COUNT(*) FROM dbo.CrmCustomerInstructions WHERE CUST = @NotHeld;
INSERT INTO @Out VALUES (N'instructions: a customer we do not hold is dropped', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

INSERT INTO @Remarks EXEC dbo.GetCustomerRemarksForCustomers @CustomerIds = @CsvAll;
SELECT @s = STRING_AGG(CONCAT(IIF(CustomerId = @C1, N'C1', N'C2'), N'=', RemarkSource), N' ') WITHIN GROUP (ORDER BY CustomerId)
FROM @Remarks;
INSERT INTO @Out VALUES (N'remarks: Priority first, CustomerRemarks fallback, C3 absent',
                         N'C1=PriorityInstructions C2=CustomerRemarks', @s,
                         IIF(@s = N'C1=PriorityInstructions C2=CustomerRemarks', 'PASS', 'FAIL'));

/* The tab emptied in Priority: the customer leaves the fingerprints, and falls back. */
DELETE FROM #InstrFp WHERE CUST = @Cust1;
INSERT INTO #InstrFp VALUES (@Cust2, 1, 1, 1);   /* someone, so the list is not empty */
DELETE FROM #InstrLines;
DELETE FROM @Summary3;
INSERT INTO @Summary3 EXEC dbo.ApplyCustomerInstructionsCache;
DELETE FROM @Remarks;
INSERT INTO @Remarks EXEC dbo.GetCustomerRemarksForCustomers @CustomerIds = @CsvAll;
SELECT @s = MAX(RemarkSource) FROM @Remarks WHERE CustomerId = @C1;
SELECT @n = COUNT(*) FROM dbo.CrmCustomerInstructions WHERE CUST = @Cust1;
INSERT INTO @Out VALUES (N'instructions: an emptied tab is removed and falls back', N'0 CustomerRemarks', CONCAT(@n, N' ', @s),
                         IIF(@n = 0 AND @s = 'CustomerRemarks', 'PASS', 'FAIL'));

ROLLBACK;

/* ── 6. Refusals, each in its own transaction ─────────────────────────────────────────── */
BEGIN TRY
    BEGIN TRAN;
    DELETE FROM #CustExt;
    EXEC dbo.ApplyCustomerAttachmentsCache;
    ROLLBACK;
    INSERT INTO @Out VALUES (N'an empty pull does not empty the file cache', N'51281', N'no error', 'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT INTO @Out VALUES (N'an empty pull does not empty the file cache', N'51281', ERROR_NUMBER(), IIF(ERROR_NUMBER() = 51281, 'PASS', 'FAIL'));
END CATCH

BEGIN TRY
    BEGIN TRAN;
    DELETE FROM #InstrFp;
    EXEC dbo.ApplyCustomerInstructionsCache;
    ROLLBACK;
    INSERT INTO @Out VALUES (N'an empty pull does not empty the instructions cache', N'51288', N'no error', 'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT INTO @Out VALUES (N'an empty pull does not empty the instructions cache', N'51288', ERROR_NUMBER(), IIF(ERROR_NUMBER() = 51288, 'PASS', 'FAIL'));
END CATCH

BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.SaveCustomerAttachmentConversion @CUST = @Cust1, @EXTFILENUM = 1001, @SourcePath = N'x', @Outcome = 1;
    ROLLBACK;
    INSERT INTO @Out VALUES (N'converted without parts is refused', N'51285', N'no error', 'FAIL');
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT INTO @Out VALUES (N'converted without parts is refused', N'51285', ERROR_NUMBER(), IIF(ERROR_NUMBER() = 51285, 'PASS', 'FAIL'));
END CATCH

/* Only the test's own file numbers: on a database where the cache is filled, these customers may
   have real rows. */
SELECT @n = (SELECT COUNT(*) FROM dbo.CrmCustomerAttachments
             WHERE (CUST IN (@Cust1, @Cust2) AND EXTFILENUM IN (1001, 1002, 1003, 1004, 1005, 1006, 1007, 2001))
                OR CUST = @NotHeld)
          + (SELECT COUNT(*) FROM dbo.CrmCustomerAttachmentConversion WHERE CUST = @Cust1 AND EXTFILENUM IN (1001, 1003))
          + (SELECT COUNT(*) FROM dbo.CrmCustomerInstructions WHERE CUST = @NotHeld);
INSERT INTO @Out VALUES (N'rolled back: no test row left behind', N'0', @n, IIF(@n = 0, 'PASS', 'FAIL'));

SELECT Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
