SET ANSI_NULLS ON;
GO
/* MBA-1085: was created with QUOTED_IDENTIFIER OFF. ON now, as dbo.CustomerContacts carries an
   indexed computed column (EmailNormalized) and every module touching it must run with it ON. */
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.VerifyCustomerPortalOtp
    ---------------------------
    Step 4 of the customer-portal login: redeem a one-time passcode.

    The comparison is done on the HMAC digest supplied by the application, and a successful
    redemption consumes the row so a code can never be used twice.  A wrong code burns one
    attempt; when AttemptsLeft reaches 0 the code is dead and a new one must be requested.

    MBA-1085: a right code is refused with 'Inactive' when the address no longer has an active
    contact row - deactivated in Priority between asking for the code and typing it in. The code
    is spent, so it cannot be tried again after a reactivation. When only the contact the code was
    issued for has been deactivated and the address is still active on another customer, the
    session is signed with that other, active identity instead.

    Result set (always exactly 1 row):
        Status        'Verified' | 'NotFound' | 'Expired' | 'TooManyAttempts' | 'Invalid' | 'Inactive'
        AttemptsLeft  tries remaining on the current code (0 unless Invalid/TooManyAttempts)
        Email, CustomerId, CustomerContactId, CustomerContactName, CustomerName  (Verified only)
*/
CREATE OR ALTER PROCEDURE dbo.VerifyCustomerPortalOtp
    @Email    NVARCHAR(100),
    @CodeHash VARBINARY(32)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @NormalizedEmail NVARCHAR(100) = LOWER(LTRIM(RTRIM(@Email)));
    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();

    DECLARE @OtpId        BIGINT,
            @StoredHash   VARBINARY(32),
            @AttemptsLeft TINYINT,
            @ExpiresAt    DATETIME2(3),
            @CustomerId   INT,
            @ContactId    INT;

    SELECT TOP (1)
        @OtpId        = o.CustomerPortalOtpId,
        @StoredHash   = o.CodeHash,
        @AttemptsLeft = o.AttemptsLeft,
        @ExpiresAt    = o.ExpiresAt,
        @CustomerId   = o.CustomerId,
        @ContactId    = o.CustomerContactId
    FROM dbo.CustomerPortalOtp AS o
    WHERE o.Email = @NormalizedEmail
      AND o.ConsumedAt IS NULL
      AND o.InvalidatedAt IS NULL
    ORDER BY o.CreatedAt DESC, o.CustomerPortalOtpId DESC;

    IF @OtpId IS NULL
    BEGIN
        SELECT CAST('NotFound' AS NVARCHAR(20)) AS Status, CAST(0 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    IF @ExpiresAt <= @Now
    BEGIN
        UPDATE dbo.CustomerPortalOtp SET InvalidatedAt = @Now WHERE CustomerPortalOtpId = @OtpId;

        SELECT CAST('Expired' AS NVARCHAR(20)) AS Status, CAST(0 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    IF @AttemptsLeft = 0
    BEGIN
        UPDATE dbo.CustomerPortalOtp SET InvalidatedAt = @Now WHERE CustomerPortalOtpId = @OtpId;

        SELECT CAST('TooManyAttempts' AS NVARCHAR(20)) AS Status, CAST(0 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    IF @StoredHash <> @CodeHash
    BEGIN
        UPDATE dbo.CustomerPortalOtp
        SET AttemptsLeft  = AttemptsLeft - 1,
            InvalidatedAt = CASE WHEN AttemptsLeft - 1 = 0 THEN @Now ELSE InvalidatedAt END
        WHERE CustomerPortalOtpId = @OtpId;

        SELECT CAST('Invalid' AS NVARCHAR(20)) AS Status, CAST(@AttemptsLeft - 1 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    /* MBA-1085: right code, but the address lost its access after the code was issued. */
    IF NOT EXISTS (SELECT 1
                   FROM dbo.CustomerContacts AS cc
                   WHERE cc.EmailNormalized = @NormalizedEmail
                     AND cc.IsDeleted = 0
                     AND cc.IsActive = 1)
    BEGIN
        UPDATE dbo.CustomerPortalOtp SET InvalidatedAt = @Now WHERE CustomerPortalOtpId = @OtpId;

        SELECT CAST('Inactive' AS NVARCHAR(20)) AS Status, CAST(0 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    /* MBA-1085 review: the address is still active somewhere, but the code was issued for a
       contact row that has since been deactivated (a partly deactivated user). The session must
       not be signed with that customer, so re-resolve to the address's current active identity,
       exactly as dbo.CreateCustomerPortalOtp step 1 resolves it: the primary customer
       (dbo.GetPortalCustomerIds), lowest active contact id within it. */
    IF NOT EXISTS (SELECT 1
                   FROM dbo.CustomerContacts AS cc
                   WHERE cc.CustomerContactId = @ContactId
                     AND cc.IsDeleted = 0
                     AND cc.IsActive = 1)
    BEGIN
        DECLARE @PrimaryCustomerId INT;

        SELECT @PrimaryCustomerId = p.CustomerId
        FROM dbo.GetPortalCustomerIds(@NormalizedEmail) AS p
        WHERE p.IsPrimary = 1;

        SELECT @ContactId = NULL, @CustomerId = NULL;

        SELECT TOP (1)
            @ContactId  = cc.CustomerContactId,
            @CustomerId = cc.CustomerId
        FROM dbo.CustomerContacts AS cc
        WHERE cc.EmailNormalized = @NormalizedEmail
          AND cc.IsDeleted = 0
          AND cc.IsActive = 1
          AND (@PrimaryCustomerId IS NULL OR cc.CustomerId = @PrimaryCustomerId)
        ORDER BY cc.CustomerContactId ASC;
    END

    /* correct code — consume it, and only then hand back the identity */
    UPDATE dbo.CustomerPortalOtp
    SET ConsumedAt = @Now
    WHERE CustomerPortalOtpId = @OtpId
      AND ConsumedAt IS NULL;

    IF @@ROWCOUNT = 0   /* raced with another redemption of the same code */
    BEGIN
        SELECT CAST('NotFound' AS NVARCHAR(20)) AS Status, CAST(0 AS TINYINT) AS AttemptsLeft,
               CAST(NULL AS NVARCHAR(100)) AS Email, CAST(NULL AS INT) AS CustomerId,
               CAST(NULL AS INT) AS CustomerContactId, CAST(NULL AS NVARCHAR(100)) AS CustomerContactName,
               CAST(NULL AS NVARCHAR(200)) AS CustomerName;
        RETURN;
    END

    SELECT
        CAST('Verified' AS NVARCHAR(20)) AS Status,
        CAST(0 AS TINYINT)               AS AttemptsLeft,
        @NormalizedEmail                 AS Email,
        @CustomerId                      AS CustomerId,
        @ContactId                       AS CustomerContactId,
        cc.CustomerContactName           AS CustomerContactName,
        c.CustomerName                   AS CustomerName
    FROM (SELECT 1 AS X) AS Anchor
    LEFT JOIN dbo.CustomerContacts AS cc ON cc.CustomerContactId = @ContactId
    LEFT JOIN dbo.Customers        AS c  ON c.CustomerId = @CustomerId;
END
GO
