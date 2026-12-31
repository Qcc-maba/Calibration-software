/*
    dbo.CrmCustomerAttachments                                                         MBA-804
    ---------------------------------------------------------------------------------------------
    Local cache of the files attached to the CUSTOMER form in Priority (the "נספחים" of the
    customer, not of an order). Filled by dbo.RefreshCustomerAttachmentsCache, read by
    dbo.GetCustomerAttachmentsToConvert, dbo.GetCustomerAttachmentCounts and
    dbo.GetCustomerAttachmentDocuments. The order's own files are MBA-930's
    dbo.CrmOrderAttachments; this is its customer-level twin, shaped the same way so the app can
    reuse the same dialog.

    WHICH FILES
    -----------
    amaba.dbo.CUSTEXTFILE, but only rows with CUSTNOTE = 0. Measured on PROD 30/12/2026:

        959,373 rows in all, 4,428 customers
          957,391 hang on a CRM activity (CUSTNOTE <> 0): automatic mails - 739k calibration-report
                  mails, 49k invoices, status updates, quote reminders; one customer has 41,547.
                  Not remarks, and far too many to show. Excluded.
            1,982 sit on the customer form itself (CUSTNOTE = 0), 771 customers: contract reviews,
                  agreements, quality agreements, purchase orders. These are the "relevant files".

    The key is (CUST, EXTFILENUM): distinct = 1,982 = row count. (CUST, LINE) is not unique
    (1,408), the same trap as EXTFILES. EXTFILENUM is a large number here (up to 20,448,560),
    not 1..n.

    MOST OF THEM CANNOT BE OPENED
    -----------------------------
    Only 629 of the 1,982 paths are on Priority's attachment share
    (\\maba-priority\Priority\Attachments\..., all from 2023 on, 601 of them .msg). The other 1,353
    were attached from a user's own drive or another server - K:\..., C:\Users\<name>\Desktop\...,
    \\Maba-fs\..., P:/Tomax/... - and only that user's computer could ever open them. They are kept
    and listed with Unavailable = 'OffShare' rather than dropped, so a coordinator can still see that
    a document exists (the rule of MBA-930 AC #4), but they are never sent to the converter: a drive
    letter means whatever it is mapped to on the sync's server, which is a guess, not the file.

        Unavailable  NULL        on the share; the sync converts it
                     'OffShare'  outside \\maba-priority\Priority\Attachments
                     'Truncated' EXTFILENAME is varchar(100) and Priority cuts longer names (1 row)
                     'NoPath'    Priority stored no path (18 rows)

    FilePath is Priority's path with '/' turned into '\' (2 share rows were written with forward
    slashes, //maba-priority/Priority/...). dbo.CrmOrderAttachments keeps the raw text instead;
    here the normal form is what both the share test and AttachmentShareMap need.

    EXTFILES.FILESIZE-style traps: CUSTEXTFILE.FILESIZE is not cached, for the same reason as there.

    AttachedAt is CURDATE (Priority minutes, local time) as UTC, so the dialog can show the newest
    agreement first.
*/
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CrmCustomerAttachments', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CrmCustomerAttachments
    (
        CUST            INT            NOT NULL,  /* = Customers.CustomerIdFromSource (MABA)      */
        EXTFILENUM      INT            NOT NULL,  /* the file's key within the customer           */
        FilePath        NVARCHAR(200)  NULL,      /* source is varchar(100); '/' turned into '\'   */
        FileExtension   NVARCHAR(20)   NULL,      /* lower case, no dot; only when openable        */
        Description     NVARCHAR(200)  NULL,      /* un-reversed, for display                      */
        DescriptionRaw  NVARCHAR(200)  NULL,      /* Priority's text, verbatim                     */
        AttachedAt      DATETIME2(0)   NULL,      /* CURDATE as UTC                                */
        Unavailable     VARCHAR(16)    NULL,      /* NULL = on the share, see the header           */
        FetchedAt       DATETIME2(3)   NOT NULL
            CONSTRAINT DF_CrmCustomerAttachments_FetchedAt DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_CrmCustomerAttachments PRIMARY KEY CLUSTERED (CUST, EXTFILENUM),
        CONSTRAINT CK_CrmCustomerAttachments_Unavailable
            CHECK (Unavailable IS NULL OR Unavailable IN ('OffShare', 'Truncated', 'NoPath'))
    );
END
GO
