/*
    Tests for MBA-1085: a contact deactivated in Priority loses the customer portal
        dbo.CheckCustomerPortalSession, dbo.RevokeCustomerPortalAccess, dbo.VerifyCustomerPortalOtp,
        dbo.CreateCustomerPortalOtp, dbo.fnOrderApprovalContactInactive,
        stg.MergeCustomersContactsData (an empty IsActive keeps the row's value)
    ---------------------------------------------------------------------------------------------
    Run against a database where the MBA-1085 objects are deployed. Anything other than 'PASS' in
    Result is a failure.

    Every case runs in its own transaction and is rolled back, so the file leaves the database as
    it found it. Results are kept in a table variable, which a rollback does not touch.

    Fixtures are made, not picked: each case inserts its own contact rows with an address under
    example.invalid, which exists in no Priority, so the Priority lookup inside
    dbo.CreateCustomerPortalOtp finds nothing whether or not the linked server is reachable. Only
    two existing customers are borrowed, picked from the data (identities differ between STAGE
    and PROD).

    dbo.CreateCustomerPortalOtp cannot be called through INSERT ... EXEC (it uses INSERT ... EXEC
    itself), so its cases are judged by what it wrote: a code row in dbo.CustomerPortalOtp or none.
    Its result set is returned to the client; ignore it.

    Sections 8 and 9 test stg.SyncCustomerContactsActiveFromPriority and
    dbo.RefreshCustomerContactActiveFromPriority through their #PhonebookFixture hook, which stands
    in for Priority, so they run on a database with no Priority link too.
*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;   /* the procedures set their own; the harness must survive their THROWs */

DECLARE @Out TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Expected NVARCHAR(60),
                    Actual NVARCHAR(60), Result NVARCHAR(10));

DROP TABLE IF EXISTS #Chk;
CREATE TABLE #Chk (Status NVARCHAR(10), Reason NVARCHAR(20), CustomerId INT, CustomerName NVARCHAR(200));
DROP TABLE IF EXISTS #Ver;
CREATE TABLE #Ver (Status NVARCHAR(20), AttemptsLeft TINYINT, Email NVARCHAR(100), CustomerId INT,
                   CustomerContactId INT, CustomerContactName NVARCHAR(100), CustomerName NVARCHAR(200));
/* Created once: a batch is compiled whole, and SQL Server refuses a second CREATE of the same
   temp table in it. Each case empties them instead. #PhonebookFixture is read only by the sync and
   refresh procedures (sections 8 and 9); every other procedure ignores it. */
DROP TABLE IF EXISTS #PortalRevokeCandidates;
CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);
DROP TABLE IF EXISTS #PhonebookFixture;
CREATE TABLE #PhonebookFixture (PHONE INT, CUST INT, EMAIL NVARCHAR(100) COLLATE DATABASE_DEFAULT,
                                INACTIVE NVARCHAR(10) COLLATE DATABASE_DEFAULT,
                                /* MBA-1115: the sync also carries ORDFLAG / MBA_NOTMAIL. NULL = not
                                   known, keeps the row's value; sections 8a-8c and 9 leave them NULL. */
                                ORDFLAG NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL,
                                NOTMAIL NVARCHAR(10) COLLATE DATABASE_DEFAULT NULL);

DECLARE @CustA INT, @CustB INT, @CustAFromSource INT, @MabaSource TINYINT;

SELECT @MabaSource = SourceId FROM dbo.Source WHERE SourceName = N'MABA';

SELECT TOP (1) @CustA = CustomerId, @CustAFromSource = CustomerIdFromSource
FROM dbo.Customers
WHERE IsDeleted = 0 AND SourceId = @MabaSource AND CustomerIdFromSource IS NOT NULL
ORDER BY CustomerId;

SELECT TOP (1) @CustB = CustomerId
FROM dbo.Customers
WHERE IsDeleted = 0 AND CustomerId <> @CustA
ORDER BY CustomerId;

DECLARE @Email NVARCHAR(100), @Id1 INT, @Id2 INT, @Now DATETIME2(3), @Hash VARBINARY(32),
        @Revoked INT, @A NVARCHAR(60), @Otp BIGINT;

/* ---------------------------------------------------------------------------------------------
   1. An active address is Active; a cookie with no issue time is not.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);

    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = 1767225600 /* 2026-01-01 */;
    SELECT @A = Status FROM #Chk;
    INSERT INTO @Out VALUES (N'1a active address, session with issue time', N'Active', @A,
                             IIF(@A = N'Active', N'PASS', N'FAIL'));

    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = NULL;
    SELECT @A = CONCAT(Status, N'/', Reason) FROM #Chk;
    INSERT INTO @Out VALUES (N'1b cookie from before MBA-1085 (no iat)', N'Inactive/NoIssueTime', @A,
                             IIF(@A = N'Inactive/NoIssueTime', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   2. Deactivated: the session is refused, revocation is recorded, open codes die, and a
      reactivation does not bring an old session back.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);
    SET @Id1 = SCOPE_IDENTITY();

    INSERT INTO dbo.CustomerPortalOtp (Email, CodeHash, CustomerId, CustomerContactId, AttemptsLeft, CreatedAt, ExpiresAt)
    VALUES (@Email, HASHBYTES('SHA2_256', 'x'), @CustA, @Id1, 5, SYSUTCDATETIME(), DATEADD(MINUTE, 10, SYSUTCDATETIME()));
    SET @Otp = SCOPE_IDENTITY();

    UPDATE dbo.CustomerContacts SET IsActive = 0 WHERE CustomerContactId = @Id1 AND CustomerId = @CustA;

    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = 1767225600 /* 2026-01-01 */;
    SELECT @A = CONCAT(Status, N'/', Reason) FROM #Chk;
    INSERT INTO @Out VALUES (N'2a deactivated address', N'Inactive/NoActiveContact', @A,
                             IIF(@A = N'Inactive/NoActiveContact', N'PASS', N'FAIL'));

    DELETE FROM #PortalRevokeCandidates;
    INSERT INTO #PortalRevokeCandidates VALUES (UPPER(@Email));   /* normalised by the procedure */
    EXEC dbo.RevokeCustomerPortalAccess @Reason = N'Test', @Revoked = @Revoked OUTPUT;
    DELETE FROM #PortalRevokeCandidates;
    SET @A = CONVERT(NVARCHAR(60), @Revoked);
    INSERT INTO @Out VALUES (N'2b revocation recorded for a fully inactive address', N'1', @A,
                             IIF(@A = N'1', N'PASS', N'FAIL'));

    SET @A = IIF(EXISTS (SELECT 1 FROM dbo.CustomerPortalOtp WHERE CustomerPortalOtpId = @Otp AND InvalidatedAt IS NOT NULL),
                 N'invalidated', N'open');
    INSERT INTO @Out VALUES (N'2c open login code killed by the revocation', N'invalidated', @A,
                             IIF(@A = N'invalidated', N'PASS', N'FAIL'));

    UPDATE dbo.CustomerContacts SET IsActive = 1 WHERE CustomerContactId = @Id1 AND CustomerId = @CustA;

    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = 1767225600 /* 2026-01-01 */;
    SELECT @A = CONCAT(Status, N'/', Reason) FROM #Chk;
    INSERT INTO @Out VALUES (N'2d reactivated - session from before the revocation', N'Inactive/Revoked', @A,
                             IIF(@A = N'Inactive/Revoked', N'PASS', N'FAIL'));

    DECLARE @NowUnix BIGINT = DATEDIFF_BIG(SECOND, CAST('1970-01-01' AS DATETIME2(3)), DATEADD(SECOND, 5, SYSUTCDATETIME()));
    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = @NowUnix;
    SELECT @A = Status FROM #Chk;
    INSERT INTO @Out VALUES (N'2e reactivated - new sign-in after the revocation', N'Active', @A,
                             IIF(@A = N'Active', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   3. Partly deactivated: still active on another customer, so nothing is revoked.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 0),
           (@CustB, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);

    DELETE FROM #PortalRevokeCandidates;
    INSERT INTO #PortalRevokeCandidates VALUES (@Email);
    EXEC dbo.RevokeCustomerPortalAccess @Reason = N'Test', @Revoked = @Revoked OUTPUT;
    DELETE FROM #PortalRevokeCandidates;
    SET @A = CONVERT(NVARCHAR(60), @Revoked);
    INSERT INTO @Out VALUES (N'3a one of two customers deactivated - no revocation', N'0', @A,
                             IIF(@A = N'0', N'PASS', N'FAIL'));

    DELETE FROM #Chk;
    INSERT INTO #Chk EXEC dbo.CheckCustomerPortalSession @Email = @Email, @IssuedAtUnix = 1767225600 /* 2026-01-01 */;
    SELECT @A = Status FROM #Chk;
    INSERT INTO @Out VALUES (N'3b one of two customers deactivated - session stays', N'Active', @A,
                             IIF(@A = N'Active', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   4. Redeeming a code: refused once the address is inactive, accepted while it is active.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
SET @Hash = HASHBYTES('SHA2_256', 'mba-1085');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 0);
    SET @Id1 = SCOPE_IDENTITY();
    INSERT INTO dbo.CustomerPortalOtp (Email, CodeHash, CustomerId, CustomerContactId, AttemptsLeft, CreatedAt, ExpiresAt)
    VALUES (@Email, @Hash, @CustA, @Id1, 5, SYSUTCDATETIME(), DATEADD(MINUTE, 10, SYSUTCDATETIME()));

    DELETE FROM #Ver;
    INSERT INTO #Ver EXEC dbo.VerifyCustomerPortalOtp @Email = @Email, @CodeHash = @Hash;
    SELECT @A = Status FROM #Ver;
    INSERT INTO @Out VALUES (N'4a right code, address deactivated', N'Inactive', @A,
                             IIF(@A = N'Inactive', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);
    SET @Id1 = SCOPE_IDENTITY();
    INSERT INTO dbo.CustomerPortalOtp (Email, CodeHash, CustomerId, CustomerContactId, AttemptsLeft, CreatedAt, ExpiresAt)
    VALUES (@Email, @Hash, @CustA, @Id1, 5, SYSUTCDATETIME(), DATEADD(MINUTE, 10, SYSUTCDATETIME()));

    DELETE FROM #Ver;
    INSERT INTO #Ver EXEC dbo.VerifyCustomerPortalOtp @Email = @Email, @CodeHash = @Hash;
    SELECT @A = Status FROM #Ver;
    INSERT INTO @Out VALUES (N'4b right code, address active', N'Verified', @A,
                             IIF(@A = N'Verified', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   5. Requesting a code: none for an inactive address, one for an active address.
      NOT in a transaction: the procedure asks Priority first, and where the link is missing (a
      local copy) or down, the error it catches would doom an open transaction and fail every
      write after it. The case removes its own rows instead - all under example.invalid.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');

INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                  IsDeleted, IsPrimary, DoNotMail, IsActive)
VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 0);

EXEC dbo.CreateCustomerPortalOtp @Email = @Email, @CodeHash = 0x01;
SET @A = CONVERT(NVARCHAR(60), (SELECT COUNT(*) FROM dbo.CustomerPortalOtp WHERE Email = @Email));
INSERT INTO @Out VALUES (N'5a code requested for an inactive address', N'0 codes', CONCAT(@A, N' codes'),
                         IIF(@A = N'0', N'PASS', N'FAIL'));

UPDATE dbo.CustomerContacts SET IsActive = 1 WHERE EmailNormalized = @Email;

EXEC dbo.CreateCustomerPortalOtp @Email = @Email, @CodeHash = 0x01;
SET @A = CONVERT(NVARCHAR(60), (SELECT COUNT(*) FROM dbo.CustomerPortalOtp WHERE Email = @Email));
INSERT INTO @Out VALUES (N'5b code requested for an active address', N'1 codes', CONCAT(@A, N' codes'),
                         IIF(@A = N'1', N'PASS', N'FAIL'));

DELETE FROM dbo.CustomerPortalOtp        WHERE Email = @Email;
DELETE FROM dbo.CustomerPortalRevocation WHERE Email = @Email;
DELETE FROM dbo.CustomerContacts         WHERE EmailNormalized = @Email AND CustomerId = @CustA;

/* ---------------------------------------------------------------------------------------------
   6. Order-approval links.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 0);
    SET @Id1 = SCOPE_IDENTITY();
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustB, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);
    SET @Id2 = SCOPE_IDENTITY();

    SET @A = (SELECT CONVERT(NVARCHAR(60), IsInactive) FROM dbo.fnOrderApprovalContactInactive(@Id1, @Email));
    INSERT INTO @Out VALUES (N'6a link to an inactive contact row', N'1', @A, IIF(@A = N'1', N'PASS', N'FAIL'));

    SET @A = (SELECT CONVERT(NVARCHAR(60), IsInactive) FROM dbo.fnOrderApprovalContactInactive(@Id2, @Email));
    INSERT INTO @Out VALUES (N'6b link to an active contact row', N'0', @A, IIF(@A = N'0', N'PASS', N'FAIL'));

    SET @A = (SELECT CONVERT(NVARCHAR(60), IsInactive) FROM dbo.fnOrderApprovalContactInactive(NULL, @Email));
    INSERT INTO @Out VALUES (N'6c no contact id, address active elsewhere', N'0', @A, IIF(@A = N'0', N'PASS', N'FAIL'));

    UPDATE dbo.CustomerContacts SET IsActive = 0 WHERE CustomerContactId = @Id2 AND CustomerId = @CustB;
    SET @A = (SELECT CONVERT(NVARCHAR(60), IsInactive) FROM dbo.fnOrderApprovalContactInactive(NULL, @Email));
    INSERT INTO @Out VALUES (N'6d no contact id, address inactive everywhere', N'1', @A, IIF(@A = N'1', N'PASS', N'FAIL'));

    SET @A = (SELECT CONVERT(NVARCHAR(60), IsInactive)
              FROM dbo.fnOrderApprovalContactInactive(NULL, N'nobody.mba1085@example.invalid'));
    INSERT INTO @Out VALUES (N'6e address that is no contact (typed by hand)', N'0', @A, IIF(@A = N'0', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   7. The merge: an empty IsActive in staging (the hourly SSIS load) keeps the row's value.
      Runs the real merge, so every staged row is merged too - inside the rolled-back transaction.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, -1085, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 0);
    SET @Id1 = SCOPE_IDENTITY();

    INSERT INTO stg.stg_CustomerContacts (CustomerContactIdFromSource, CustomerContactName, CustomerContactEmail,
                                          CustomerId, SourceSystem, IsActive)
    VALUES (-1085, N'MBA-1085 test renamed', @Email, @CustAFromSource, N'MABA', NULL);

    EXEC stg.MergeCustomersContactsData;

    SELECT @A = CONCAT(CustomerContactName, N' / IsActive=', IsActive)
    FROM dbo.CustomerContacts WHERE CustomerContactId = @Id1 AND CustomerId = @CustA;
    INSERT INTO @Out VALUES (N'7a staged with empty IsActive: name updated, flag kept',
                             N'MBA-1085 test renamed / IsActive=0', @A,
                             IIF(@A = N'MBA-1085 test renamed / IsActive=0', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   8. The 5-minute sync, against #PhonebookFixture instead of Priority (MBA-1085 review).
      Fixture contacts carry negative Priority ids, which no real PHONEBOOK row has.
   --------------------------------------------------------------------------------------------- */
DECLARE @Err INT;
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 sync', @Email, -10851, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1),
           (@CustA, N'MBA-1085 sync deleted', @Email, -10852, @MabaSource, SYSUTCDATETIME(), 1, 0, 0, 1),
           (@CustA, N'MBA-1085 sync hand-made', @Email, NULL, NULL, SYSUTCDATETIME(), 0, 0, 0, 1);

    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE)
    VALUES (-10851, @CustAFromSource, @Email, N'Y'),
           (-10852, @CustAFromSource, @Email, N'Y');

    EXEC stg.SyncCustomerContactsActiveFromPriority;   /* dry run */
    SET @A = CONVERT(NVARCHAR(60), (SELECT COUNT(*) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND IsActive = 0));
    INSERT INTO @Out VALUES (N'8a sync dry run writes nothing', N'0 inactive', CONCAT(@A, N' inactive'),
                             IIF(@A = N'0', N'PASS', N'FAIL'));

    SET @Err = 0;
    BEGIN TRY
        EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = 0;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
    END CATCH
    /* The refusal dooms the harness transaction under XACT_ABORT: only reads are allowed until it is
       rolled back - even a table-variable insert is refused. Read, roll back, then record. */
    SET @A = CONCAT(@Err, N' / ', (SELECT COUNT(*) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND IsActive = 0));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
INSERT INTO @Out VALUES (N'8b sync over @MaxChanges is refused and writes nothing', N'51086 / 0', @A,
                         IIF(@A = N'51086 / 0', N'PASS', N'FAIL'));

SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 sync', @Email, -10851, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1),
           (@CustA, N'MBA-1085 sync deleted', @Email, -10852, @MabaSource, SYSUTCDATETIME(), 1, 0, 0, 1);

    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE)
    VALUES (-10851, @CustAFromSource, @Email, N'Y'),
           (-10852, @CustAFromSource, @Email, N'Y');

    EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = 10;

    SET @A = CONCAT((SELECT IsActive FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10851),
                    N' / deleted ',
                    (SELECT IsActive FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10852),
                    N' / revoked ',
                    (SELECT COUNT(*) FROM dbo.CustomerPortalRevocation WHERE Email = @Email));
    INSERT INTO @Out VALUES (N'8c sync applies: deactivates, skips the deleted row, revokes', N'0 / deleted 1 / revoked 1', @A,
                             IIF(@A = N'0 / deleted 1 / revoked 1', N'PASS', N'FAIL'));
    DELETE FROM #PhonebookFixture;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* MBA-1115: the sync also carries ORDFLAG -> IsPrimary and MBA_NOTMAIL -> DoNotMail.
     -10854 active, 0/0, Priority Y/Y             -> 1/1, stays active
     -10855 already inactive, 1/0, Priority ''/Y  -> 0/1; no IsActive change, so no revocation
     -10856 1/1, fixture flags NULL (not known)   -> untouched                                  */
SET @Email = CONCAT(N'mba1115.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 sync on',      @Email, -10854, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1),
           (@CustA, N'MBA-1115 sync inactive', @Email, -10855, @MabaSource, SYSUTCDATETIME(), 0, 1, 0, 0),
           (@CustA, N'MBA-1115 sync unknown',  @Email, -10856, @MabaSource, SYSUTCDATETIME(), 0, 1, 1, 1);

    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE, ORDFLAG, NOTMAIL)
    VALUES (-10854, @CustAFromSource, @Email, N'',  N'Y', N'Y'),
           (-10855, @CustAFromSource, @Email, N'Y', N'',  N'Y'),
           (-10856, @CustAFromSource, @Email, N'',  NULL, NULL);

    EXEC stg.SyncCustomerContactsActiveFromPriority;   /* dry run */
    SET @A = CONCAT((SELECT CONCAT(IsPrimary, DoNotMail) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10854),
                    N' ',
                    (SELECT CONCAT(IsPrimary, DoNotMail) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10855));
    INSERT INTO @Out VALUES (N'8d sync dry run leaves IsPrimary/DoNotMail alone', N'00 10', @A,
                             IIF(@A = N'00 10', N'PASS', N'FAIL'));

    EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = 10;

    SET @A = CONCAT((SELECT CONCAT(IsPrimary, DoNotMail, IsActive) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10854),
                    N' ',
                    (SELECT CONCAT(IsPrimary, DoNotMail, IsActive) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10855),
                    N' ',
                    (SELECT CONCAT(IsPrimary, DoNotMail, IsActive) FROM dbo.CustomerContacts WHERE EmailNormalized = @Email AND CustomerContactIdFromSource = -10856),
                    N' / revoked ',
                    (SELECT COUNT(*) FROM dbo.CustomerPortalRevocation WHERE Email = @Email));
    INSERT INTO @Out VALUES (N'8e sync applies flags (P,D,A): on / off+on, no revoke / NULL kept',
                             N'111 010 111 / revoked 0', @A,
                             IIF(@A = N'111 010 111 / revoked 0', N'PASS', N'FAIL'));
    DELETE FROM #PhonebookFixture;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* MBA-1115 review: IsActive and the flags are guarded separately; one refused kind does not
   block the other, and the refusal still raises so the job fails visibly.
     -10857 active, 0/0, Priority INACTIVE=Y, flags ''/''  -> an IsActive change only
     -10858 active, 0/0, Priority INACTIVE='', flags Y/Y   -> a flag change only
   8f: flags refused (@MaxFlagChanges = 0)  -> -10857 deactivated + revoked, -10858 untouched, 51087
   8g: IsActive refused (@MaxChanges = 0)   -> -10858 gets 1/1, -10857 stays active, 51086
   The refusal dooms the harness transaction (as in 8b): read, roll back, then record. */
SET @Email = CONCAT(N'mba1115.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
DECLARE @Email2 NVARCHAR(100) = CONCAT(N'b.', @Email);
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 guard active', @Email,  -10857, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1),
           (@CustA, N'MBA-1115 guard flags',  @Email2, -10858, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1);

    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE, ORDFLAG, NOTMAIL)
    VALUES (-10857, @CustAFromSource, @Email,  N'Y', N'',  N''),
           (-10858, @CustAFromSource, @Email2, N'',  N'Y', N'Y');

    SET @Err = 0;
    BEGIN TRY
        EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = 10, @MaxFlagChanges = 0;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
    END CATCH
    SET @A = CONCAT(@Err, N' / A=',
                    (SELECT IsActive FROM dbo.CustomerContacts WHERE CustomerContactIdFromSource = -10857 AND CustomerId = @CustA),
                    N' revoked ', (SELECT COUNT(*) FROM dbo.CustomerPortalRevocation WHERE Email = @Email),
                    N' / PD=',
                    (SELECT CONCAT(IsPrimary, DoNotMail) FROM dbo.CustomerContacts WHERE CustomerContactIdFromSource = -10858 AND CustomerId = @CustA));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
INSERT INTO @Out VALUES (N'8f flags refused: IsActive still applied and revoked, 51087',
                         N'51087 / A=0 revoked 1 / PD=00', @A,
                         IIF(@A = N'51087 / A=0 revoked 1 / PD=00', N'PASS', N'FAIL'));

BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1115 guard active', @Email,  -10857, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1),
           (@CustA, N'MBA-1115 guard flags',  @Email2, -10858, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1);

    /* again: 8f's fixture rows went with its rollback (temp tables are transactional) */
    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE, ORDFLAG, NOTMAIL)
    VALUES (-10857, @CustAFromSource, @Email,  N'Y', N'',  N''),
           (-10858, @CustAFromSource, @Email2, N'',  N'Y', N'Y');

    SET @Err = 0;
    BEGIN TRY
        EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = 0, @MaxFlagChanges = 10;
    END TRY
    BEGIN CATCH
        SET @Err = ERROR_NUMBER();
    END CATCH
    SET @A = CONCAT(@Err, N' / A=',
                    (SELECT IsActive FROM dbo.CustomerContacts WHERE CustomerContactIdFromSource = -10857 AND CustomerId = @CustA),
                    N' / PD=',
                    (SELECT CONCAT(IsPrimary, DoNotMail) FROM dbo.CustomerContacts WHERE CustomerContactIdFromSource = -10858 AND CustomerId = @CustA));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
DELETE FROM #PhonebookFixture;
INSERT INTO @Out VALUES (N'8g IsActive refused: flags still applied, 51086',
                         N'51086 / A=1 / PD=11', @A,
                         IIF(@A = N'51086 / A=1 / PD=11', N'PASS', N'FAIL'));

/* ---------------------------------------------------------------------------------------------
   9. The sign-in refresh (dbo.RefreshCustomerContactActiveFromPriority), against the fixture.
   --------------------------------------------------------------------------------------------- */
DROP TABLE IF EXISTS #Ref;
CREATE TABLE #Ref (Status NVARCHAR(20), RowsUpdated INT, EmailsRevoked INT);
DECLARE @OldEmail NVARCHAR(100);

SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
SET @OldEmail = CONCAT(N'old.', @Email);
BEGIN TRANSACTION;
    /* Priority has moved contact -10853 to @Email and deactivated it; the mirror still holds the old address. */
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail,
                                      CustomerContactIdFromSource, SourceId, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 refresh', @OldEmail, -10853, @MabaSource, SYSUTCDATETIME(), 0, 0, 0, 1);

    DELETE FROM #PhonebookFixture;
    INSERT INTO #PhonebookFixture (PHONE, CUST, EMAIL, INACTIVE) VALUES (-10853, @CustAFromSource, @Email, N'Y');

    DELETE FROM #Ref;
    INSERT INTO #Ref EXEC dbo.RefreshCustomerContactActiveFromPriority @Email = @Email;
    SET @A = CONCAT((SELECT Status FROM #Ref), N' / old revoked ',
                    (SELECT COUNT(*) FROM dbo.CustomerPortalRevocation WHERE Email = @OldEmail),
                    N' / new revoked ',
                    (SELECT COUNT(*) FROM dbo.CustomerPortalRevocation WHERE Email = @Email));
    INSERT INTO @Out VALUES (N'9a refresh revokes the address on the row, not the one asked about',
                             N'Refreshed / old revoked 1 / new revoked 0', @A,
                             IIF(@A = N'Refreshed / old revoked 1 / new revoked 0', N'PASS', N'FAIL'));

    /* Rate-limited address: Priority is not asked at all. */
    INSERT INTO dbo.CustomerPortalOtp (Email, CodeHash, AttemptsLeft, CreatedAt, ExpiresAt)
    SELECT @Email, 0x01, 5, SYSUTCDATETIME(), DATEADD(MINUTE, 10, SYSUTCDATETIME())
    FROM (VALUES (1), (2), (3), (4), (5)) AS n (x);

    DELETE FROM #Ref;
    INSERT INTO #Ref EXEC dbo.RefreshCustomerContactActiveFromPriority @Email = @Email;
    SET @A = (SELECT Status FROM #Ref);
    INSERT INTO @Out VALUES (N'9b refresh skips Priority for a rate-limited address', N'RateLimited', @A,
                             IIF(@A = N'RateLimited', N'PASS', N'FAIL'));
    DELETE FROM #PhonebookFixture;
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

/* ---------------------------------------------------------------------------------------------
   10. Partly deactivated between code and redemption: the session goes to the active customer.
   --------------------------------------------------------------------------------------------- */
SET @Email = CONCAT(N'mba1085.', LEFT(REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N''), 12), N'@example.invalid');
SET @Hash = HASHBYTES('SHA2_256', 'mba-1085-partial');
BEGIN TRANSACTION;
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustA, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);
    SET @Id1 = SCOPE_IDENTITY();
    INSERT INTO dbo.CustomerContacts (CustomerId, CustomerContactName, CustomerContactEmail, CreateDate,
                                      IsDeleted, IsPrimary, DoNotMail, IsActive)
    VALUES (@CustB, N'MBA-1085 test', @Email, SYSUTCDATETIME(), 0, 0, 0, 1);

    INSERT INTO dbo.CustomerPortalOtp (Email, CodeHash, CustomerId, CustomerContactId, AttemptsLeft, CreatedAt, ExpiresAt)
    VALUES (@Email, @Hash, @CustA, @Id1, 5, SYSUTCDATETIME(), DATEADD(MINUTE, 10, SYSUTCDATETIME()));

    UPDATE dbo.CustomerContacts SET IsActive = 0 WHERE CustomerContactId = @Id1 AND CustomerId = @CustA;

    DELETE FROM #Ver;
    INSERT INTO #Ver EXEC dbo.VerifyCustomerPortalOtp @Email = @Email, @CodeHash = @Hash;
    SELECT @A = CONCAT(Status, N' / ', IIF(CustomerId = @CustB, N'active customer', N'deactivated customer')) FROM #Ver;
    INSERT INTO @Out VALUES (N'10a code issued for a now-inactive contact, address active elsewhere',
                             N'Verified / active customer', @A,
                             IIF(@A = N'Verified / active customer', N'PASS', N'FAIL'));
IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

SELECT Seq, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
