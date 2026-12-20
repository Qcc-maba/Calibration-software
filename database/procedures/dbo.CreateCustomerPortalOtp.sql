SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.CreateCustomerPortalOtp
    ---------------------------
    Step 3 of the customer-portal login: issue a one-time passcode for an e-mail that belongs to a
    customer contact. The application generates the 6-digit code, hashes it (HMAC-SHA256 + server
    pepper) and passes only @CodeHash here - the plaintext code never reaches the database.

    Identity resolution is hybrid:
      1. dbo.CustomerContacts - the local mirror of Priority.
      2. Priority PHONEBOOK over the linked server, when the mirror does not know the e-mail. The
         mirror only carries ~2k of the ~22k contacts that exist in Priority, so without this step
         most legitimate contacts are told their address is unknown.

    A contact found only in Priority is materialised into dbo.CustomerContacts before the code is
    issued. That is deliberate: every other portal procedure resolves the customer by looking the
    logged-in e-mail up in CustomerContacts, so a session with no row there would authenticate and
    then show an empty portal. The inserted row carries SourceId/CustomerContactIdFromSource exactly
    as the Priority sync would write them, so the sync can still match it.

    A Priority contact whose customer does not exist locally is rejected - there would be no
    CustomerId to scope the portal's data by.

    Any previously issued, still-open code for the same e-mail is invalidated, so only the newest
    code can ever be redeemed.

    MBA-1085 - a contact deactivated in Priority cannot sign in, from the moment it is deactivated
    ---------------------------------------------------------------------------------------------
    Priority is asked FIRST now, on every code request, not only when the mirror misses: the mirror
    is kept in step every 5 minutes (stg.SyncCustomerContactsActiveFromPriority), and sign-in must
    not wait for that. Whatever Priority says about this address's PHONEBOOK rows is written to
    the matching mirror rows on the spot; an address left with no active row has its sessions
    revoked (dbo.RevokeCustomerPortalAccess). If the linked server cannot be reached, the mirror
    alone decides, as before. The extra lookup costs ~0.5 s per code request.

    Only ACTIVE rows can become an identity, in the mirror and from Priority. A known address with
    nothing active left gets 'Inactive', which the portal shows as "You can no longer access your
    account." (decided on MBA-1085). An address unknown everywhere still gets 'EmailNotFound'.

    Result set (always exactly 1 row):
        Status        'Created' | 'EmailNotFound' | 'Inactive' | 'RateLimited'
        ExpiresAt     UTC expiry of the new code (NULL unless Created)
        RetryAfterSec seconds until the rate-limit window frees up (NULL unless RateLimited)
        IdentitySource 'Mirror' | 'Priority' | NULL
        CustomerId, CustomerContactId, CustomerContactName, CustomerName, MatchCount
*/
CREATE OR ALTER PROCEDURE dbo.CreateCustomerPortalOtp
    @Email         NVARCHAR(100),
    @CodeHash      VARBINARY(32),
    @TtlSeconds    INT     = 600,   /* code lifetime            */
    @MaxAttempts   TINYINT = 5,     /* wrong-code tries allowed  */
    @MaxPerWindow  INT     = 5,     /* codes issued per window   */
    @WindowSeconds INT     = 900,
    @RequestIp     NVARCHAR(45) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @NormalizedEmail NVARCHAR(100) = LOWER(LTRIM(RTRIM(@Email)));
    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();

    DECLARE @CustomerId        INT,
            @CustomerContactId INT,
            @ContactName       NVARCHAR(100),
            @ContactPhone      NVARCHAR(100),
            @CustomerName      NVARCHAR(200),
            @PriorityPhone     INT,
            @MatchCount        INT = 0,
            @IdentitySource    NVARCHAR(10),
            @PrioritySourceId  TINYINT;

    /* ---------- 0. MBA-1085: what Priority says about this address right now ---------- */
    CREATE TABLE #PriorityContacts
        (PHONE INT, CUST INT, NAME NVARCHAR(100) COLLATE DATABASE_DEFAULT, PHONENUM NVARCHAR(50) COLLATE DATABASE_DEFAULT,
         INACTIVE NVARCHAR(10) COLLATE DATABASE_DEFAULT);

    DECLARE @PriorityReached BIT = 0;

    BEGIN TRY
        INSERT INTO #PriorityContacts (PHONE, CUST, NAME, PHONENUM, INACTIVE)
        EXEC dbo.GetPriorityContactsByEmail @Email = @NormalizedEmail;

        SET @PriorityReached = 1;
    END TRY
    BEGIN CATCH
        /* linked server unreachable - the mirror alone decides */
        DELETE FROM #PriorityContacts;
    END CATCH

    IF @PriorityReached = 1 AND EXISTS (SELECT 1 FROM #PriorityContacts)
    BEGIN
        /* Bring this address's mirror rows in line with Priority, matched as the contact sync
           matches them (PHONE + the customer's source). The 5-minute sync would do the same. */
        CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);

        BEGIN TRANSACTION;

            UPDATE cc
            SET cc.IsActive     = CASE WHEN p.INACTIVE = N'Y' THEN 0 ELSE 1 END,
                cc.UpdatedDate  = GETDATE(),
                cc.UpdateUserID = 0
            FROM dbo.CustomerContacts AS cc
            INNER JOIN dbo.Customers AS c
                    ON c.CustomerId = cc.CustomerId
            INNER JOIN #PriorityContacts AS p
                    ON p.PHONE = cc.CustomerContactIdFromSource
                   AND p.CUST  = c.CustomerIdFromSource
                   AND cc.SourceId = c.SourceId
            WHERE cc.IsActive <> CASE WHEN p.INACTIVE = N'Y' THEN 0 ELSE 1 END;

            IF @@ROWCOUNT > 0
            BEGIN
                INSERT INTO #PortalRevokeCandidates (Email) VALUES (@NormalizedEmail);
                EXEC dbo.RevokeCustomerPortalAccess @Reason = N'SignIn';
            END

        COMMIT TRANSACTION;
    END

    /* ---------- 1. local mirror ---------- */
    /* MBA-943: this row becomes the SESSION - CustomerId and CustomerName are signed into the
       cookie and shown in the portal header. Taking the lowest CustomerContactId greeted
       davide@iscar.co.il as "ישקר בע"מ", a company record holding none of his devices, while
       every screen below listed devices from three other ישקר divisions. Prefer the primary
       customer (most devices); NULL falls through to the original rule, so the Priority
       fallback path and brand-new customers behave exactly as before. */
    DECLARE @PrimaryCustomerId INT;
    SELECT @PrimaryCustomerId = CustomerId
    FROM dbo.GetPortalCustomerIds(@NormalizedEmail)
    WHERE IsPrimary = 1;

    SELECT TOP (1)
        @CustomerContactId = cc.CustomerContactId,
        @CustomerId        = cc.CustomerId,
        @ContactName       = cc.CustomerContactName
    FROM dbo.CustomerContacts AS cc
    WHERE cc.IsDeleted = 0
      AND ISNULL(cc.IsActive, 1) = 1   /* Priority's INACTIVE - see dbo.GetPortalCustomerIds */
      AND LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) = @NormalizedEmail
      AND (@PrimaryCustomerId IS NULL OR cc.CustomerId = @PrimaryCustomerId)
    ORDER BY cc.CustomerContactId ASC;

    IF @CustomerContactId IS NOT NULL
    BEGIN
        SET @IdentitySource = N'Mirror';

        SELECT @MatchCount = COUNT(DISTINCT cc.CustomerId)
        FROM dbo.CustomerContacts AS cc
        WHERE cc.IsDeleted = 0
          AND ISNULL(cc.IsActive, 1) = 1
          AND LOWER(LTRIM(RTRIM(cc.CustomerContactEmail))) = @NormalizedEmail;
    END
    ELSE
    BEGIN
        /* ---------- 2. Priority fallback (already read in step 0) ---------- */
        /* MBA-1085: only Priority rows that are not INACTIVE can become an identity. */
        SELECT TOP (1)
            @PriorityPhone    = p.PHONE,
            @CustomerId       = c.CustomerId,
            @PrioritySourceId = c.SourceId,
            @ContactName      = LEFT(LTRIM(RTRIM(p.NAME)), 100),
            @ContactPhone     = LEFT(LTRIM(RTRIM(p.PHONENUM)), 100)
        FROM #PriorityContacts AS p
        INNER JOIN dbo.Customers AS c
                ON c.CustomerIdFromSource = p.CUST
               AND c.IsDeleted = 0
        WHERE ISNULL(p.INACTIVE, N'') <> N'Y'
        ORDER BY p.PHONE ASC;

        IF @PriorityPhone IS NOT NULL
            SELECT @MatchCount = COUNT(DISTINCT c.CustomerId)
            FROM #PriorityContacts AS p
            INNER JOIN dbo.Customers AS c
                    ON c.CustomerIdFromSource = p.CUST
                   AND c.IsDeleted = 0
            WHERE ISNULL(p.INACTIVE, N'') <> N'Y';

        IF @PriorityPhone IS NOT NULL AND @CustomerId IS NOT NULL
        BEGIN
            /* materialise so the rest of the portal can resolve this visitor */
            INSERT INTO dbo.CustomerContacts
                (CustomerId, CustomerContactName, CustomerContactPhone, CustomerContactEmail,
                 CustomerContactIdFromSource, SourceId, CreateDate, IsDeleted, IsActive)
            SELECT @CustomerId, @ContactName, @ContactPhone, @NormalizedEmail,
                   @PriorityPhone, ISNULL(@PrioritySourceId, 1), @Now, 0, 1
            WHERE NOT EXISTS (   /* another concurrent request may have just created it */
                SELECT 1 FROM dbo.CustomerContacts AS cc
                WHERE cc.IsDeleted = 0
                  AND cc.IsActive = 1
                  AND cc.EmailNormalized = @NormalizedEmail
            );

            /* MBA-1085: never hand back an inactive row of the same address. */
            SELECT TOP (1) @CustomerContactId = cc.CustomerContactId
            FROM dbo.CustomerContacts AS cc
            WHERE cc.IsDeleted = 0
              AND cc.IsActive = 1
              AND cc.EmailNormalized = @NormalizedEmail
            ORDER BY cc.CustomerContactId ASC;

            SET @IdentitySource = N'Priority';
        END
    END

    /* MBA-1085: a known address with nothing active left - deactivated, not unknown. */
    IF @CustomerContactId IS NULL
       AND (   EXISTS (SELECT 1 FROM dbo.CustomerContacts AS cc
                       WHERE cc.IsDeleted = 0 AND cc.EmailNormalized = @NormalizedEmail)
            OR EXISTS (SELECT 1 FROM #PriorityContacts AS p
                       INNER JOIN dbo.Customers AS c
                               ON c.CustomerIdFromSource = p.CUST
                              AND c.IsDeleted = 0))
    BEGIN
        SELECT
            CAST('Inactive' AS NVARCHAR(20)) AS Status,
            CAST(NULL AS DATETIME2(3))       AS ExpiresAt,
            CAST(NULL AS INT)                AS RetryAfterSec,
            CAST(NULL AS INT)                AS CustomerId,
            CAST(NULL AS INT)                AS CustomerContactId,
            CAST(NULL AS NVARCHAR(100))      AS CustomerContactName,
            CAST(NULL AS NVARCHAR(200))      AS CustomerName,
            CAST(0 AS INT)                   AS MatchCount,
            CAST(NULL AS NVARCHAR(10))       AS IdentitySource;
        RETURN;
    END

    IF @CustomerContactId IS NULL
    BEGIN
        SELECT
            CAST('EmailNotFound' AS NVARCHAR(20)) AS Status,
            CAST(NULL AS DATETIME2(3))            AS ExpiresAt,
            CAST(NULL AS INT)                     AS RetryAfterSec,
            CAST(NULL AS INT)                     AS CustomerId,
            CAST(NULL AS INT)                     AS CustomerContactId,
            CAST(NULL AS NVARCHAR(100))           AS CustomerContactName,
            CAST(NULL AS NVARCHAR(200))           AS CustomerName,
            CAST(0 AS INT)                        AS MatchCount,
            CAST(NULL AS NVARCHAR(10))            AS IdentitySource;
        RETURN;
    END

    SELECT @CustomerName = c.CustomerName
    FROM dbo.Customers AS c
    WHERE c.CustomerId = @CustomerId
      AND c.IsDeleted = 0;

    /* ---- rate limit: at most @MaxPerWindow codes per e-mail per window ---- */
    DECLARE @IssuedInWindow INT, @OldestInWindow DATETIME2(3);

    SELECT
        @IssuedInWindow = COUNT(*),
        @OldestInWindow = MIN(o.CreatedAt)
    FROM dbo.CustomerPortalOtp AS o
    WHERE o.Email = @NormalizedEmail
      AND o.CreatedAt > DATEADD(SECOND, -@WindowSeconds, @Now);

    IF @IssuedInWindow >= @MaxPerWindow
    BEGIN
        SELECT
            CAST('RateLimited' AS NVARCHAR(20)) AS Status,
            CAST(NULL AS DATETIME2(3))          AS ExpiresAt,
            DATEDIFF(SECOND, @Now, DATEADD(SECOND, @WindowSeconds, @OldestInWindow)) AS RetryAfterSec,
            @CustomerId          AS CustomerId,
            @CustomerContactId   AS CustomerContactId,
            @ContactName         AS CustomerContactName,
            @CustomerName        AS CustomerName,
            @MatchCount          AS MatchCount,
            @IdentitySource      AS IdentitySource;
        RETURN;
    END

    DECLARE @ExpiresAt DATETIME2(3) = DATEADD(SECOND, @TtlSeconds, @Now);

    BEGIN TRY
        BEGIN TRANSACTION;

            /* only the newest code stays redeemable */
            UPDATE dbo.CustomerPortalOtp
            SET InvalidatedAt = @Now
            WHERE Email = @NormalizedEmail
              AND ConsumedAt IS NULL
              AND InvalidatedAt IS NULL;

            INSERT INTO dbo.CustomerPortalOtp
                (Email, CodeHash, CustomerId, CustomerContactId, AttemptsLeft, CreatedAt, ExpiresAt, RequestIp)
            VALUES
                (@NormalizedEmail, @CodeHash, @CustomerId, @CustomerContactId, @MaxAttempts, @Now, @ExpiresAt, @RequestIp);

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT
        CAST('Created' AS NVARCHAR(20)) AS Status,
        @ExpiresAt           AS ExpiresAt,
        CAST(NULL AS INT)    AS RetryAfterSec,
        @CustomerId          AS CustomerId,
        @CustomerContactId   AS CustomerContactId,
        @ContactName         AS CustomerContactName,
        @CustomerName        AS CustomerName,
        @MatchCount          AS MatchCount,
        @IdentitySource      AS IdentitySource;
END

GO
