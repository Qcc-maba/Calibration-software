/*
    dbo.CrmCustomerAttachmentPart                                                       MBA-804
    ---------------------------------------------------------------------------------------------
    One row per openable piece of a customer attachment, written by ReportArchiveSync through
    dbo.SaveCustomerAttachmentConversion. The customer-level twin of dbo.CrmOrderAttachmentPart
    (MBA-930): a .msg (601 of the 629 openable customer files) is the mail body plus each document
    inside it; any other file is one part. A part that could not be produced is a row too, with
    Error set and no StorageKey, so the screen can say a document exists but does not open.

      PartId      "body" for the mail itself, otherwise a hash of the enclosed file's name.
      Seq         display order: body first, then documents as the mail lists them.
      Name        the mail subject or the enclosed file's name.
      Kind        MailBody | Document | Error.
      StorageKey  customer-attachments/<CUST>/<EXTFILENUM>/<PartId>.pdf
      FileSize    bytes of the PDF.

    Idempotent: creates the table only when it is missing.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CrmCustomerAttachmentPart', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CrmCustomerAttachmentPart
    (
        CUST        INT            NOT NULL,
        EXTFILENUM  INT            NOT NULL,
        PartId      VARCHAR(40)    NOT NULL,
        Seq         INT            NOT NULL,
        Name        NVARCHAR(400)  NOT NULL,
        Kind        VARCHAR(16)    NOT NULL,
        Error       NVARCHAR(400)  NULL,
        StorageKey  NVARCHAR(400)  NULL,
        FileSize    BIGINT         NULL,
        CONSTRAINT PK_CrmCustomerAttachmentPart PRIMARY KEY CLUSTERED (CUST, EXTFILENUM, PartId),
        CONSTRAINT CK_CrmCustomerAttachmentPart_Kind CHECK (Kind IN ('MailBody', 'Document', 'Error')),
        /* Exactly one of the two: a part either opens or says why it does not. */
        CONSTRAINT CK_CrmCustomerAttachmentPart_KeyOrError CHECK (
            (StorageKey IS NOT NULL AND Error IS NULL AND Kind <> 'Error')
         OR (StorageKey IS NULL AND Error IS NOT NULL AND Kind = 'Error'))
    );
END
GO
