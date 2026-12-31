/*
    dbo.SaveCustomerAttachmentConversion                                                MBA-804
    ---------------------------------------------------------------------------------------------
    Records one attempt of ReportArchiveSync to convert a customer attachment, in
    dbo.CrmCustomerAttachmentConversion, and for a successful one replaces its parts in
    dbo.CrmCustomerAttachmentPart. Called only AFTER every PDF is in S3, so the screen can never
    offer a part that opens nothing. The customer-level twin of dbo.SaveOrderAttachmentConversion
    (MBA-930): same parameters with @CUST in place of @ORD, same rules.

    Parameters
      @CUST, @EXTFILENUM INT            (required) the attachment
      @SourcePath        NVARCHAR(200)  (required) the path converted, as the cache stores it
      @Outcome           TINYINT        (required) 1 converted, 2 temporary failure, 3 not found
      @Detail            NVARCHAR(400)  = NULL     why, for 2-3
      @MergedStorageKey  NVARCHAR(400)  = NULL     for 1
      @PartsJson         NVARCHAR(MAX)  = NULL     for 1, required: a JSON array of
                         {"partId","seq","name","kind","error","storageKey","fileSize"}

    Outcome 1 replaces the parts as a whole, in one transaction. Outcomes 2-3 keep the parts and
    MergedStorageKey of an earlier success, so a PDF that was served once stays served - but only
    for the same path. A failed attempt on a new path (the file was re-attached) drops them.

    Idempotent: one row per attachment, updated in place. The caller is a service with its own
    DryRun, which skips this call, so there is no @Apply here.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.SaveCustomerAttachmentConversion
    @CUST             INT,
    @EXTFILENUM       INT,
    @SourcePath       NVARCHAR(200),
    @Outcome          TINYINT,
    @Detail           NVARCHAR(400) = NULL,
    @MergedStorageKey NVARCHAR(400) = NULL,
    @PartsJson        NVARCHAR(MAX) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @CUST IS NULL OR @EXTFILENUM IS NULL OR NULLIF(@SourcePath, N'') IS NULL OR @Outcome IS NULL
        THROW 51283, N'SaveCustomerAttachmentConversion: CUST, EXTFILENUM, SourcePath and Outcome are required.', 1;

    IF @Outcome NOT IN (1, 2, 3)
        THROW 51284, N'SaveCustomerAttachmentConversion: Outcome must be 1 (converted), 2 (unreadable) or 3 (not found).', 1;

    IF @Outcome = 1 AND (@PartsJson IS NULL OR ISJSON(@PartsJson) = 0)
        THROW 51285, N'SaveCustomerAttachmentConversion: a converted attachment needs its parts as a JSON array.', 1;

    DECLARE @Parts TABLE
    (
        PartId     VARCHAR(40)   NOT NULL PRIMARY KEY,
        Seq        INT           NOT NULL,
        Name       NVARCHAR(400) NOT NULL,
        Kind       VARCHAR(16)   NOT NULL,
        Error      NVARCHAR(400) NULL,
        StorageKey NVARCHAR(400) NULL,
        FileSize   BIGINT        NULL
    );

    IF @Outcome = 1
    BEGIN
        INSERT INTO @Parts (PartId, Seq, Name, Kind, Error, StorageKey, FileSize)
        SELECT j.partId, j.seq, LEFT(j.name, 400), j.kind, LEFT(j.error, 400), j.storageKey, j.fileSize
        FROM OPENJSON(@PartsJson)
             WITH (partId     VARCHAR(40)    '$.partId',
                   seq        INT            '$.seq',
                   name       NVARCHAR(1000) '$.name',
                   kind       VARCHAR(16)    '$.kind',
                   error      NVARCHAR(1000) '$.error',
                   storageKey NVARCHAR(400)  '$.storageKey',
                   fileSize   BIGINT         '$.fileSize') AS j;

        IF NOT EXISTS (SELECT 1 FROM @Parts)
            THROW 51286, N'SaveCustomerAttachmentConversion: a converted attachment has at least one part (an error part counts).', 1;
    END

    DECLARE @IsConverted BIT = IIF(@Outcome = 1, 1, 0);

    BEGIN TRAN;

    /* A failed attempt keeps an earlier success only when it was the SAME file. When Priority
       re-attached the file under a new path, the old parts are another document: kept, they would
       be shown under the new file's name, and once SourcePath took the new path the mismatch could
       no longer be seen (review of #185). So they go, and the file reads Failed until it converts. */
    DECLARE @PathChanged BIT = IIF(EXISTS (
        SELECT 1 FROM dbo.CrmCustomerAttachmentConversion
        WHERE CUST = @CUST AND EXTFILENUM = @EXTFILENUM AND SourcePath <> @SourcePath), 1, 0);

    UPDATE dbo.CrmCustomerAttachmentConversion
    SET SourcePath       = @SourcePath,
        Outcome          = @Outcome,
        Detail           = IIF(@IsConverted = 1, NULL, @Detail),
        MergedStorageKey = CASE WHEN @IsConverted = 1 THEN @MergedStorageKey
                                WHEN @PathChanged = 1 THEN NULL
                                ELSE MergedStorageKey END,
        AttemptedAt      = SYSUTCDATETIME(),
        ConvertedAt      = CASE WHEN @IsConverted = 1 THEN SYSUTCDATETIME()
                                WHEN @PathChanged = 1 THEN NULL
                                ELSE ConvertedAt END
    WHERE CUST = @CUST AND EXTFILENUM = @EXTFILENUM;

    IF @@ROWCOUNT = 0
        INSERT INTO dbo.CrmCustomerAttachmentConversion
            (CUST, EXTFILENUM, SourcePath, Outcome, Detail, MergedStorageKey, ConvertedAt)
        VALUES
            (@CUST, @EXTFILENUM, @SourcePath, @Outcome,
             IIF(@IsConverted = 1, NULL, @Detail),
             IIF(@IsConverted = 1, @MergedStorageKey, NULL),
             IIF(@IsConverted = 1, SYSUTCDATETIME(), NULL));

    IF @IsConverted = 1 OR @PathChanged = 1
        DELETE FROM dbo.CrmCustomerAttachmentPart WHERE CUST = @CUST AND EXTFILENUM = @EXTFILENUM;

    IF @IsConverted = 1
    BEGIN
        INSERT INTO dbo.CrmCustomerAttachmentPart
            (CUST, EXTFILENUM, PartId, Seq, Name, Kind, Error, StorageKey, FileSize)
        SELECT @CUST, @EXTFILENUM, PartId, Seq, Name, Kind, Error, StorageKey, FileSize
        FROM @Parts;
    END

    COMMIT;
END
GO
