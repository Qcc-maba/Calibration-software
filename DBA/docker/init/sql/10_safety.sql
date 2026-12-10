-- Cross-environment safety toggles (MIGRATION-AND-FIX-PLAN.md 3.1).
-- A fresh container has no SQL Agent jobs, no Database Mail and no linked servers, so the
-- job/mail/linked-server risks are absent by construction. What still matters:
--   * a measured login (calib_test) instead of app_prod's db_owner habit  [also the init marker]
--   * scrambling every real e-mail address if production data was restored
--   * defensively removing any linked server that a restore might have carried
-- entrypoint.sh runs this on EVERY container start, not only the first: every step is idempotent,
-- so a run that failed partway, or a volume set up by an older version of this script, is
-- finished on the next `docker compose up` instead of being skipped as "already initialised".
-- Scripting variable: CALIB_TEST_PASSWORD.
SET NOCOUNT ON;
SET XACT_ABORT ON;

-- 1) Measured login (NOT sysadmin / db_owner). Serves as the "already initialised" marker for the
--    restore/bootstrap step in entrypoint.sh.
IF NOT EXISTS (SELECT 1 FROM sys.sql_logins WHERE name = 'calib_test')
BEGIN
    DECLARE @pwd sysname = REPLACE(N'$(CALIB_TEST_PASSWORD)', N'''', N'''''');
    EXEC(N'CREATE LOGIN calib_test WITH PASSWORD = N''' + @pwd + N''', CHECK_POLICY = OFF;');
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
        -- Only a SQL user that was mapped to a login can be re-linked; a Windows user or one
        -- created WITHOUT LOGIN cannot, and needs dropping by hand.
        IF NOT EXISTS (SELECT 1 FROM sys.database_principals
                       WHERE name = 'calib_test' AND type = 'S' AND authentication_type = 1)
            THROW 50001, 'The restored calib_test user is not a login-mapped SQL user, so it cannot be re-linked. Drop it in CalibratorTest and restart the container.', 1;
        ALTER USER calib_test WITH LOGIN = calib_test;
        PRINT 'Re-linked orphaned user calib_test to its login.';
    END

    -- A restored user may still carry the db_owner membership it had on the source server.
    IF IS_ROLEMEMBER('db_owner', 'calib_test') = 1
    BEGIN
        ALTER ROLE db_owner DROP MEMBER calib_test;
        PRINT 'Removed calib_test from db_owner (carried over by the restore).';
    END

    ALTER ROLE db_datareader ADD MEMBER calib_test;
    ALTER ROLE db_datawriter ADD MEMBER calib_test;
    GRANT EXECUTE TO calib_test;   -- run procedures, but not db_owner
    PRINT 'calib_test granted datareader + datawriter + execute (not db_owner).';
END
GO

-- 2) Scramble every real e-mail address: each (n)varchar/(n)char column named like '%mail%' in
--    every schema (dbo, stg, etl), except Source.EmailDomain, which holds a domain, not an address.
--    Each distinct original address maps to ONE scrambled address, the same in every table:
--        m<first 16 hex chars of SHA2_256(lower(trim(address)))>@example.test
--    so whatever PROD shares stays shared and whatever differs stays different: a person who is a
--    contact at several customers still opens all of them in the portal, staging rows still match
--    their dbo.CustomerContacts row (a sync MERGE overwrites nothing), and a staff address in
--    dbo.Users still matches the same person's contact row. The hash input is cast to nvarchar so
--    varchar and nvarchar columns agree.
--    Values already on @example.test are left alone, so re-running is a no-op. .test is reserved
--    (RFC 2606) and never delivers. To sign in as a contact, look its address up:
--        SELECT CustomerContactEmail FROM dbo.CustomerContacts WHERE CustomerContactId = <id>;
--    To read the mail a local service sends, point it at the Mailpit catcher in docker-compose.yml
--    (http://localhost:8025), not at a real relay.
IF DB_ID('CalibratorTest') IS NOT NULL
BEGIN
    USE CalibratorTest;

    DECLARE @schema sysname, @table sysname, @col sysname, @chars int, @hex int, @sql nvarchar(max);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT s.name, t.name, c.name,
               CASE WHEN c.max_length = -1 THEN 4000
                    WHEN c.system_type_id IN (231, 239) THEN c.max_length / 2   -- nvarchar/nchar
                    ELSE c.max_length END
        FROM sys.columns c
        JOIN sys.tables t ON t.object_id = c.object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id
        WHERE c.name LIKE '%mail%'
          AND c.system_type_id IN (167, 175, 231, 239) -- (n)varchar/(n)char
          AND c.is_computed = 0
          AND t.temporal_type <> 1                     -- history tables cannot be updated
          AND NOT (t.name = 'Source' AND c.name = 'EmailDomain');
    OPEN c; FETCH NEXT FROM c INTO @schema, @table, @col, @chars;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        -- 'm' + hex + '@example.test' = 14 + hex characters; 16 hex fits every column today.
        SET @hex = CASE WHEN @chars - 14 > 16 THEN 16 ELSE @chars - 14 END;
        IF @hex < 8
            THROW 50002, 'An e-mail column is too narrow for a scrambled address; extend 10_safety.sql before using this database.', 1;

        SET @sql = N'UPDATE ' + QUOTENAME(@schema) + N'.' + QUOTENAME(@table) +
                   N' SET ' + QUOTENAME(@col) + N' = CONCAT(N''m'', LEFT(CONVERT(varchar(64), HASHBYTES(''SHA2_256'', ' +
                   N'CAST(LOWER(LTRIM(RTRIM(' + QUOTENAME(@col) + N'))) AS nvarchar(4000))), 2), ' +
                   CAST(@hex AS nvarchar(4)) + N'), N''@example.test'')' +
                   N' WHERE RTRIM(' + QUOTENAME(@col) + N') LIKE N''%@%''' +
                   N' AND RTRIM(' + QUOTENAME(@col) + N') NOT LIKE N''%@example.test'';';
        EXEC (@sql);
        PRINT CONCAT('Scrambled ', @schema, '.', @table, '.', @col, ' (', @@ROWCOUNT, ' rows)');
        FETCH NEXT FROM c INTO @schema, @table, @col, @chars;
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
