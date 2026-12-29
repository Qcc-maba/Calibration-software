/*
    Tests for MBA-1115: stg.MergeCustomersContactsData keeps IsPrimary and DoNotMail when the
    staged value is empty (the hourly SSIS load), and still applies a staged 0 or 1 (the MBA-922
    full loader).
    ---------------------------------------------------------------------------------------------
    Run against a database where the MBA-1115 merge is deployed. Anything other than 'PASS' in
    Result is a failure.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. Results are kept in a table variable, which a rollback does not touch. The real
    merge runs, so whatever else sits in stg.stg_CustomerContacts is merged too - inside the
    rolled-back transaction.

    Fixture contacts carry negative Priority ids, which no real PHONEBOOK row has, and addresses
    under example.invalid. One existing MABA customer is borrowed, picked from the data
    (identities differ between STAGE and PROD).
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(80),
                    Actual NVARCHAR(80), Result NVARCHAR(10));

DECLARE @CustA INT, @CustAFromSource INT, @MabaSource TINYINT, @Id INT, @A NVARCHAR(80),
        @Email NVARCHAR(100), @Before DATETIME;

SELECT @MabaSource = SourceId FROM dbo.Source WHERE SourceName = N'MABA';

SELECT TOP (1) @CustA = CustomerId, @CustAFromSource = CustomerIdFromSource
FROM dbo.Customers
WHERE IsDeleted = 0 AND SourceId = @MabaSource AND CustomerIdFromSource IS NOT NULL
ORDER BY CustomerId;

SET @Email = CONCAT(N'mba1115.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');

/* ---------------------------------------------------------------------------------------------
   1. Empty flags in staging (the SSIS load) keep a row's 1/1, while another change is applied.
      This is the bug: they used to be reset to 0.
   --------------------------------------------------------------------------------------------- */
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 test', @Email, -1115, @MabaSource, SYSUTCDATETIME(), 0, 1, 1, 1);
    SET @Id = SCOPE_IDENTITY();

    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsPrimary, DoNotMail, IsActive)
    VALUES (-1115, N'MBA-1115 renamed', @Email, @CustAFromSource, N'MABA', NULL, NULL, NULL);

    EXEC stg.MergeCustomersContactsData;

    SET @A = NULL;
    SELECT @A = CONCAT(CustomerContactName, N' / P=', IsPrimary, N' D=', DoNotMail)
    FROM dbo.CustomerContacts WHERE CustomerContactId = @Id AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'1 empty flags + renamed: name updated, 1/1 kept',
                             N'MBA-1115 renamed / P=1 D=1', @A,
                             IIF(@A = N'MBA-1115 renamed / P=1 D=1', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   2. Empty flags and nothing else different: the row is not touched at all (the change test is
      NULL-aware - an empty flag is not a difference).
   --------------------------------------------------------------------------------------------- */
BEGIN TRANSACTION;
    SET @Before = '2020-01-01';
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate, UpdatedDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 test', @Email, -1115, @MabaSource, SYSUTCDATETIME(), @Before, 0, 1, 1, 1);
    SET @Id = SCOPE_IDENTITY();

    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsPrimary, DoNotMail, IsActive)
    VALUES (-1115, N'MBA-1115 test', @Email, @CustAFromSource, N'MABA', NULL, NULL, NULL);

    EXEC stg.MergeCustomersContactsData;

    SET @A = NULL;
    SELECT @A = CONCAT(IIF(UpdatedDate = @Before, N'untouched', N'updated'), N' / P=', IsPrimary, N' D=', DoNotMail)
    FROM dbo.CustomerContacts WHERE CustomerContactId = @Id AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'2 empty flags, nothing else differs: row untouched',
                             N'untouched / P=1 D=1', @A,
                             IIF(@A = N'untouched / P=1 D=1', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   3. A staged 0 (the full loader: Priority cleared the flag) turns a 1 off, and only that.
   --------------------------------------------------------------------------------------------- */
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 test', @Email, -1115, @MabaSource, SYSUTCDATETIME(), 0, 1, 1, 1);
    SET @Id = SCOPE_IDENTITY();

    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsPrimary, DoNotMail, IsActive)
    VALUES (-1115, N'MBA-1115 test', @Email, @CustAFromSource, N'MABA', 0, 1, 1);

    EXEC stg.MergeCustomersContactsData;

    SET @A = NULL;
    SELECT @A = CONCAT(N'P=', IsPrimary, N' D=', DoNotMail)
    FROM dbo.CustomerContacts WHERE CustomerContactId = @Id AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'3 staged IsPrimary 0: turned off, DoNotMail kept',
                             N'P=0 D=1', @A, IIF(@A = N'P=0 D=1', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   4. A staged 1 turns a 0 on - including when it is the only difference.
   --------------------------------------------------------------------------------------------- */
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 test', @Email, -1115, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1);
    SET @Id = SCOPE_IDENTITY();

    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsPrimary, DoNotMail, IsActive)
    VALUES (-1115, N'MBA-1115 test', @Email, @CustAFromSource, N'MABA', NULL, 1, NULL);

    EXEC stg.MergeCustomersContactsData;

    SET @A = NULL;
    SELECT @A = CONCAT(N'P=', IsPrimary, N' D=', DoNotMail)
    FROM dbo.CustomerContacts WHERE CustomerContactId = @Id AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'4 staged DoNotMail 1 as the only change: turned on',
                             N'P=0 D=1', @A, IIF(@A = N'P=0 D=1', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   5. A new contact with empty flags is inserted as 0/0 (and active), as before.
   --------------------------------------------------------------------------------------------- */
BEGIN TRANSACTION;
    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsPrimary, DoNotMail, IsActive)
    VALUES (-1116, N'MBA-1115 new', @Email, @CustAFromSource, N'MABA', NULL, NULL, NULL);

    EXEC stg.MergeCustomersContactsData;

    SET @A = NULL;
    SELECT @A = CONCAT(N'P=', IsPrimary, N' D=', DoNotMail, N' A=', IsActive)
    FROM dbo.CustomerContacts
    WHERE CustomerContactIdFromSource = -1116 AND SourceId = @MabaSource AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'5 new contact with empty flags: inserted 0/0, active',
                             N'P=0 D=0 A=1', @A, IIF(@A = N'P=0 D=0 A=1', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
GO
