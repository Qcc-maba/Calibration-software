-- Cross-environment safety toggles (MIGRATION-AND-FIX-PLAN.md 3.1).
-- A fresh container has no SQL Agent jobs, no Database Mail and no linked servers, so the
-- job/mail/linked-server risks are absent by construction. What still matters:
--   * a measured login (calib_test) instead of app_prod's db_owner habit  [also the init marker]
--   * scrambling every real e-mail address if production data was restored
--   * defensively removing any linked server that a restore might have carried
-- Scripting variables: CALIB_TEST_PASSWORD, SCRAMBLE_MAILBOX ('none', or a mailbox such as
-- name@domain to turn every address into a plus-address of it - see 2) below).
SET NOCOUNT ON;
SET XACT_ABORT ON;

-- 1) Measured login (NOT sysadmin / db_owner). Serves as the "already initialised" marker.
IF NOT EXISTS (SELECT 1 FROM sys.sql_logins WHERE name = 'calib_test')
BEGIN
    DECLARE @pwd sysname = N'$(CALIB_TEST_PASSWORD)';
    EXEC('CREATE LOGIN calib_test WITH PASSWORD = ''' + @pwd + N''', CHECK_POLICY = OFF;');
    PRINT 'Created login calib_test.';
END
GO

IF DB_ID('CalibratorTest') IS NOT NULL
BEGIN
    USE CalibratorTest;

    IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'calib_test')
    BEGIN
        CREATE USER calib_test FOR LOGIN calib_test;
        PRINT 'Created user calib_test.';
    END
    -- A restored .bak brings its own calib_test user, carrying the SID of the server it came
    -- from. It no longer matches the login created above, so the login cannot open the database.
    ELSE IF NOT EXISTS (
        SELECT 1 FROM sys.database_principals dp
        JOIN sys.server_principals sp ON sp.sid = dp.sid
        WHERE dp.name = 'calib_test')
    BEGIN
        ALTER USER calib_test WITH LOGIN = calib_test;
        PRINT 'Re-linked orphaned user calib_test to its login.';
    END

    ALTER ROLE db_datareader ADD MEMBER calib_test;
    ALTER ROLE db_datawriter ADD MEMBER calib_test;
    GRANT EXECUTE TO calib_test;   -- run procedures, but not db_owner
    PRINT 'calib_test granted datareader + datawriter + execute (not db_owner).';
END
GO

-- 2) Scramble every real e-mail address: each (n)varchar/(n)char column named like '%mail%' in
--    every schema (dbo, stg, etl), except Source.EmailDomain, which holds a domain, not an address.
--    dbo.Users and dbo.CustomerContacts get one stable address per row, keyed by their id, so a
--    portal lookup by e-mail still lands on exactly one contact. Other columns (logs, staging)
--    get one address per table.
--    SCRAMBLE_MAILBOX = 'none'          -> user<ID>@example.test, contact<ID>@example.test, <table>@example.test
--    SCRAMBLE_MAILBOX = name@domain     -> name+u<ID>@domain,     name+c<ID>@domain,     name+<table>@domain
--    The second form lets a developer receive portal codes and report mails for any user or contact,
--    and nobody else does.
IF DB_ID('CalibratorTest') IS NOT NULL
BEGIN
    USE CalibratorTest;

    DECLARE @mailbox nvarchar(256) = LTRIM(RTRIM(N'$(SCRAMBLE_MAILBOX)'));
    DECLARE @local nvarchar(128) = NULL, @domain nvarchar(128) = NULL;
    IF @mailbox LIKE N'_%@_%' AND @mailbox NOT LIKE N'%@%@%'
    BEGIN
        SET @local  = LEFT(@mailbox, CHARINDEX(N'@', @mailbox) - 1);
        SET @domain = SUBSTRING(@mailbox, CHARINDEX(N'@', @mailbox) + 1, 128);
        PRINT 'Scrambling e-mails to plus-addresses of ' + @mailbox + '.';
    END
    ELSE IF @mailbox NOT IN (N'', N'none')
        PRINT 'WARN: SCRAMBLE_MAILBOX is not name@domain - scrambling to @example.test instead.';

    DECLARE @schema sysname, @table sysname, @col sysname, @sql nvarchar(max), @addr nvarchar(400);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT s.name, t.name, c.name
        FROM sys.columns c
        JOIN sys.tables t ON t.object_id = c.object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id
        WHERE c.name LIKE '%mail%'
          AND c.system_type_id IN (167, 175, 231, 239) -- (n)varchar/(n)char
          AND NOT (t.name = 'Source' AND c.name = 'EmailDomain');
    OPEN c; FETCH NEXT FROM c INTO @schema, @table, @col;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- @addr is a T-SQL expression evaluated per row.
        IF @schema = 'dbo' AND @table = 'Users' AND COL_LENGTH('dbo.Users', 'ID') IS NOT NULL
            SET @addr = CASE WHEN @local IS NULL
                THEN N'CONCAT(''user'', [ID], ''@example.test'')'
                ELSE N'CONCAT(N' + QUOTENAME(@local + N'+u', '''') + N', [ID], N' + QUOTENAME(N'@' + @domain, '''') + N')' END;
        ELSE IF @schema = 'dbo' AND @table = 'CustomerContacts' AND COL_LENGTH('dbo.CustomerContacts', 'CustomerContactId') IS NOT NULL
            SET @addr = CASE WHEN @local IS NULL
                THEN N'CONCAT(''contact'', [CustomerContactId], ''@example.test'')'
                ELSE N'CONCAT(N' + QUOTENAME(@local + N'+c', '''') + N', [CustomerContactId], N' + QUOTENAME(N'@' + @domain, '''') + N')' END;
        ELSE
            SET @addr = QUOTENAME(CASE WHEN @local IS NULL
                THEN LOWER(@table) + N'@example.test'
                ELSE @local + N'+' + LOWER(@table) + N'@' + @domain END, '''');

        SET @sql = N'UPDATE ' + QUOTENAME(@schema) + N'.' + QUOTENAME(@table) +
                   N' SET ' + QUOTENAME(@col) + N' = ' + @addr +
                   N' WHERE ' + QUOTENAME(@col) + N' LIKE ''%@%'';';
        EXEC (@sql);
        PRINT CONCAT('Scrambled ', @schema, '.', @table, '.', @col, ' (', @@ROWCOUNT, ' rows)');
        FETCH NEXT FROM c INTO @schema, @table, @col;
    END
    CLOSE c; DEALLOCATE c;
END
GO

-- 3) Defensive: drop any linked server a restore might have carried (a container should have none).
DECLARE @srv sysname;
DECLARE ls CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.servers WHERE is_linked = 1;
OPEN ls; FETCH NEXT FROM ls INTO @srv;
WHILE @@FETCH_STATUS = 0
BEGIN
    EXEC sp_dropserver @server = @srv, @droplogins = 'droplogins';
    PRINT 'Dropped linked server: ' + @srv;
    FETCH NEXT FROM ls INTO @srv;
END
CLOSE ls; DEALLOCATE ls;
GO
