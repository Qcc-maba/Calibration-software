/*
    dbo.CrmCustomerAttachmentConversion                                                 MBA-804
    ---------------------------------------------------------------------------------------------
    One row per customer attachment (CUST, EXTFILENUM) that ReportArchiveSync has tried to convert
    to PDF and copy to S3. Its parts are in dbo.CrmCustomerAttachmentPart. The customer-level twin
    of dbo.CrmOrderAttachmentConversion (MBA-930): same columns, same meaning, keyed by CUST.

    A table of its own rather than columns on dbo.CrmCustomerAttachments, because a refresh of that
    cache deletes the files Priority removed and must not forget what was converted.

      SourcePath        the path converted. A different path in the cache means Priority
                        re-attached the file, and it is converted again.
      Outcome           the LAST attempt: 1 converted, 2 temporary failure (retried after hours),
                        3 not found (retried after days).
      Detail            why, for 2-3.
      MergedStorageKey  all parts as one PDF, or the only part's key; NULL when nothing converted.
      AttemptedAt       UTC of the last attempt. ConvertedAt: UTC of the last outcome 1.

    A failed attempt keeps the parts of an earlier success, but only for the same path: when the
    file was re-attached under a new path, the old parts are dropped
    (dbo.SaveCustomerAttachmentConversion).

    Idempotent: creates the table only when it is missing.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CrmCustomerAttachmentConversion', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CrmCustomerAttachmentConversion
    (
        CUST             INT            NOT NULL,
        EXTFILENUM       INT            NOT NULL,
        SourcePath       NVARCHAR(200)  NOT NULL,
        Outcome          TINYINT        NOT NULL,
        Detail           NVARCHAR(400)  NULL,
        MergedStorageKey NVARCHAR(400)  NULL,
        AttemptedAt      DATETIME2(3)   NOT NULL CONSTRAINT DF_CrmCustomerAttachmentConversion_AttemptedAt DEFAULT (SYSUTCDATETIME()),
        ConvertedAt      DATETIME2(3)   NULL,
        CONSTRAINT PK_CrmCustomerAttachmentConversion PRIMARY KEY CLUSTERED (CUST, EXTFILENUM),
        CONSTRAINT CK_CrmCustomerAttachmentConversion_Outcome CHECK (Outcome IN (1, 2, 3))
    );
END
GO
