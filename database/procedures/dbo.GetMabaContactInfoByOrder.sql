/*
    dbo.GetMabaContactInfoByOrder
    ---------------------------------------------------------------------------------------------
    The contacts the coordinator can call about an order.

    MBA-922 (2026-12-21)
    --------------------
    Since the contacts sync takes every Priority PHONEBOOK row instead of only the ORDFLAG one, a
    customer has 5.6 contacts on average (PROD: 60,393 contacts for 10,806 customers), and one of
    them may be Priority's designated orders contact. The screen shows that one and lists the rest,
    so this now returns:
      - ContactId, a stable key for the list;
      - IsPrimary (ORDFLAG in Priority), and it sorts first among the reachable contacts;
      - DoNotMail (MBA_NOTMAIL in Priority), so the screen can say so next to the address.
    It also skips contacts that are deleted here (IsDeleted) or inactive in Priority (IsActive,
    kept in step by MBA-1085). Every customer-facing mail already filters on both
    (dbo.GetOrderApprovalDetails, MBA-888); this screen did not. PROD has 0 such rows today, but
    the first MBA-1085 sync is expected to mark ~9,000 inactive, and the card would then offer
    people who have left the customer.
    Both flags are NOT NULL DEFAULT 0, but the hourly merge writes ISNULL(staging, 0) on every
    matched row, so it can reset them to 0: a 0 here may mean "not known" rather than "no" (PROD
    has 220 IsPrimary rows where Priority flags ~2,500). The ISNULLs below are harmless and stay.

    WHAT IS STILL TRUE OF THIS PROCEDURE
    ------------------------------------
    It returns every contact on the CUSTOMER; there is nothing tying a contact to an order. 86 rows
    for LA26102918 and 188 for LA26102923 are the real number of contacts on those customers.

    The ordering is part of the contract: reachable contacts first, the primary one first among
    them, named ones next. The caller still scores the rows, but it does not depend on chance to
    see a usable one. A primary contact with no phone and no e-mail does not jump ahead of a
    reachable one.
*/
CREATE OR ALTER PROCEDURE [dbo].[GetMabaContactInfoByOrder]
    @OrderID NVARCHAR(100)
AS
BEGIN
    SET NOCOUNT ON;

    SELECT
        wp.OrderNumber,
        cc.CustomerContactId                    AS ContactId,
        cc.CustomerContactName                  AS ContactPersonName,
        cc.CustomerContactPersonRole            AS ContactPersonRole,
        cc.CustomerContactPhone                 AS PhoneNumber,
        cc.CustomerContactAdditionalPhoneNumber AS AdditionalPhoneNumber,
        cc.CustomerContactEmail                 AS Email,
        CAST(ISNULL(cc.IsPrimary, 0) AS BIT)    AS IsPrimary,
        CAST(ISNULL(cc.DoNotMail, 0) AS BIT)    AS DoNotMail
    FROM [dbo].[OrderWorkPlans] AS wp
    JOIN [dbo].[CustomerContacts] AS cc ON cc.CustomerId = wp.CustomerId
    WHERE wp.OrderNumber = @OrderID
      AND wp.IsCancelled = 0
      AND ISNULL(cc.IsDeleted, 0) = 0
      AND ISNULL(cc.IsActive, 1) = 1
    ORDER BY
        /* Someone you can actually reach comes first. '0' sits in these phone columns as a
           placeholder and is not a number anyone can dial. */
        CASE
            WHEN NULLIF(LTRIM(RTRIM(ISNULL(cc.CustomerContactEmail, ''))), '') IS NOT NULL THEN 0
            WHEN NULLIF(LTRIM(RTRIM(ISNULL(cc.CustomerContactPhone, ''))), '') NOT IN ('', '0') THEN 0
            WHEN NULLIF(LTRIM(RTRIM(ISNULL(cc.CustomerContactAdditionalPhoneNumber, ''))), '') NOT IN ('', '0') THEN 0
            ELSE 1
        END,
        /* Priority's designated orders contact next. */
        CASE WHEN ISNULL(cc.IsPrimary, 0) = 1 THEN 0 ELSE 1 END,
        /* Then anything with a real name, so the placeholder rows sink to the bottom. */
        CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(cc.CustomerContactName, ''))), '') IS NULL THEN 1 ELSE 0 END,
        cc.CustomerContactName,
        cc.CustomerContactId;
END
