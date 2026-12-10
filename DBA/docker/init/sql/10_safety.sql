-- Cross-environment safety toggles (MIGRATION-AND-FIX-PLAN.md 3.1).
-- A fresh container has no SQL Agent jobs, no Database Mail and no linked servers, so the
-- job/mail/linked-server risks are absent by construction. What still matters:
--   * a measured login (calib_test) instead of app_prod's db_owner habit  [also the init marker]
--   * scrambling every real e-mail address if production data was restored
--   * defensively removing any linked server that a restore might have carried
-- Scripting variable: CALIB_TEST_PASSWORD.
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
--    dbo.Users and dbo.CustomerContacts get one stable address per row, keyed by their id
--    (user<ID>@example.test, contact<ID>@example.test), so a portal lookup by e-mail still lands on
--    exactly one contact. Other columns (logs, staging) get <table>@example.test.
--    .test is reserved (RFC 2606) and never delivers. To read the mail a local service sends, point
--    it at the Mailpit catcher in docker-compose.yml (http://localhost:8025), not at a real relay.
IF DB_ID('CalibratorTest') IS NOT NULL
BEGIN
    USE CalibratorTest;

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
            SET @addr = N'CONCAT(''user'', [ID], ''@example.test'')';
        ELSE IF @schema = 'dbo' AND @table = 'CustomerContacts' AND COL_LENGTH('dbo.CustomerContacts', 'CustomerContactId') IS NOT NULL
            SET @addr = N'CONCAT(''contact'', [CustomerContactId], ''@example.test'')';
        ELSE
            SET @addr = QUOTENAME(LOWER(@table) + N'@example.test', '''');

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
