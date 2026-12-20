/*
    dbo.GetPriorityContactsByEmail
    ------------------------------
    Reads the Priority phone book (amaba.dbo.PHONEBOOK) over the linked server for one e-mail.

    Why OPENQUERY and not a plain four-part join: the local predicate
    `LOWER(LTRIM(RTRIM(p.EMAIL))) = @Email` cannot be pushed to the remote server, so SQL Server
    drags all ~25k rows across and filters here - measured at 4.6s per lookup. Pushing the same
    filter through OPENQUERY runs it remotely and returns in ~0.5s.

    The linked server has RPC OUT disabled, so parameters cannot be passed with `EXEC ... AT`; the
    e-mail is therefore embedded in the remote query text with both nesting levels escaped.
    Callers still validate the address before calling.

    Callers consume this with INSERT ... EXEC, so it must not use INSERT ... EXEC itself.

    MBA-1085: also returns INACTIVE ('Y' or ''), Priority's own flag for a contact who has left.
    Before this, an address whose mirror rows were all inactive fell through to this lookup and
    was signed in from the very PHONEBOOK row Priority had deactivated. The column is new at the
    END of the result, and every INSERT ... EXEC caller (dbo.CreateCustomerPortalOtp,
    dbo.GetCustomerPortalContactByEmail) must declare it - deploy those two together with this.
*/
CREATE OR ALTER PROCEDURE dbo.GetPriorityContactsByEmail
    @Email NVARCHAR(100)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @NormalizedEmail NVARCHAR(100) = LOWER(LTRIM(RTRIM(@Email)));

    IF @NormalizedEmail IS NULL OR @NormalizedEmail = ''
    BEGIN
        SELECT CAST(NULL AS INT) AS PHONE, CAST(NULL AS INT) AS CUST,
               CAST(NULL AS NVARCHAR(100)) AS NAME, CAST(NULL AS NVARCHAR(50)) AS PHONENUM,
               CAST(NULL AS NVARCHAR(10)) AS INACTIVE
        WHERE 1 = 0;
        RETURN;
    END

    DECLARE @Quote CHAR(1) = CHAR(39);

    /* the statement as the remote server will see it */
    DECLARE @RemoteQuery NVARCHAR(MAX) =
        N'SELECT PHONE, CUST, NAME, PHONENUM, INACTIVE = LTRIM(RTRIM(ISNULL(INACTIVE, ''''))) FROM amaba.dbo.PHONEBOOK WHERE LOWER(LTRIM(RTRIM(EMAIL))) = '
        + @Quote + REPLACE(@NormalizedEmail, @Quote, @Quote + @Quote) + @Quote;

    /* MBA-1028: the Priority server comes from dbo.PriorityLinkedServer, never from this file. */
    DECLARE @PriorityLink NVARCHAR(258);
    EXEC dbo.GetPriorityLinkedServer @QuotedName = @PriorityLink OUTPUT;

    /* ... wrapped as a string literal inside OPENQUERY, so every quote doubles again */
    DECLARE @Sql NVARCHAR(MAX) =
        N'SELECT PHONE, CUST, NAME, PHONENUM, INACTIVE FROM OPENQUERY(' + @PriorityLink + N', '
        + @Quote + REPLACE(@RemoteQuery, @Quote, @Quote + @Quote) + @Quote + N')';

    EXEC sp_executesql @Sql;
END
GO
