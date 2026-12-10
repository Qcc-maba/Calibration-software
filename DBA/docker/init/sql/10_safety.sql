-- Cross-environment safety toggles (MIGRATION-AND-FIX-PLAN.md 3.1).
-- A fresh container has no SQL Agent jobs, no Database Mail and no linked servers, so the
-- job/mail/linked-server risks are absent by construction. What still matters:
--   * scrambling every real e-mail address if production data was restored
--   * defensively removing any linked server that a restore might have carried
--   * a measured login (calib_test) instead of app_prod's db_owner habit  [also the init marker]
-- entrypoint.sh runs this on EVERY container start, not only the first: every step is idempotent,
-- so a run that failed partway, or a volume set up by an older version of this script, is
-- finished on the next `docker compose up` instead of being skipped as "already initialised".
-- Order matters: the scramble comes first, so no permissions problem can stop it, and the
-- calib_test login (the marker that stops entrypoint.sh restoring the .bak again) comes after it.
-- A column the scramble could not handle is reported at the very end, after the marker exists,
-- so the failure is loud but the next start does not restore the backup over local work.
-- Scripting variable: CALIB_TEST_PASSWORD.
SET NOCOUNT ON;
SET XACT_ABORT ON;

-- Columns the scramble could not handle; reported by the last batch. A #table survives across
-- the GO batches of one sqlcmd session.
IF OBJECT_ID('tempdb..#scramble_failures') IS NOT NULL DROP TABLE #scramble_failures;
CREATE TABLE #scramble_failures (col nvarchar(400) NOT NULL, reason nvarchar(2000) NOT NULL);
GO

-- 1) Scramble every real e-mail address: each (n)varchar/(n)char column named like '%mail%' in
--    every schema (dbo, stg, etl), except Source.EmailDomain, which holds a domain, not an address.
--    Each distinct original address maps to ONE scrambled address, the same in every table:
--        m<first 16 hex chars of SHA2_256(lower(trim(address)))>@example.test   (30 characters)
--    so whatever PROD shares stays shared and whatever differs stays different: a person who is a
--    contact at several customers still opens all of them in the portal, staging rows still match
--    their dbo.CustomerContacts row (a sync MERGE overwrites nothing), and a staff address in
--    dbo.Users still matches the same person's contact row. The hash input is cast to nvarchar so
--    varchar and nvarchar columns agree. The hash is unsalted: contact names stay in clear text in
--    the same rows, so making a guessed address unconfirmable would protect little.
--    A column narrower than 30 characters gets the fixed placeholder n@example.test instead.
--    Values already in exactly one of those two shapes are left alone, so re-running is a no-op;
--    anything else holding an '@' (a recipient list ending in @example.test included) is scrambled.
--    .test is reserved (RFC 2606) and never delivers. To sign in as a contact, look its address up:
--        SELECT CustomerContactEmail FROM dbo.CustomerContacts WHERE CustomerContactId = <id>;
--    To read the mail a local service sends, point it at the Mailpit catcher in docker-compose.yml
--    (http://localhost:8025), not at a real relay.
--    Each column is handled on its own: one that fails is recorded and the rest still run.
IF DB_ID('CalibratorTest') IS NOT NULL
BEGIN
    USE CalibratorTest;

    DECLARE @shape nvarchar(200) = N'm' + REPLICATE(N'[0-9A-F]', 16) + N'@example.test';
    DECLARE @schema sysname, @table sysname, @col sysname, @chars int, @temporal tinyint,
            @value nvarchar(400), @sql nvarchar(max), @name nvarchar(400);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT s.name, t.name, c.name,
               CASE WHEN c.max_length = -1 THEN 4000
                    WHEN c.system_type_id IN (231, 239) THEN c.max_length / 2   -- nvarchar/nchar
                    ELSE c.max_length END,
               t.temporal_type
        FROM sys.columns c
        JOIN sys.tables t ON t.object_id = c.object_id
        JOIN sys.schemas s ON s.schema_id = t.schema_id
        WHERE c.name LIKE '%mail%'
          AND c.system_type_id IN (167, 175, 231, 239) -- (n)varchar/(n)char
          AND c.is_computed = 0
          AND t.temporal_type <> 1                     -- history tables: reported via their table
          AND NOT (t.name = 'Source' AND c.name = 'EmailDomain')
        ORDER BY CASE WHEN s.name = 'dbo' AND t.name IN ('CustomerContacts', 'Users') THEN 0 ELSE 1 END,
                 s.name, t.name, c.name;
    OPEN c; FETCH NEXT FROM c INTO @schema, @table, @col, @chars, @temporal;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @name = CONCAT(@schema, '.', @table, '.', @col);
        BEGIN TRY
            -- Updating a system-versioned table copies every real address into its history table,
            -- which this loop cannot update. Turn versioning off and scramble both by hand.
            IF @temporal = 2
                THROW 50003, 'system-versioned table: the update would copy the real addresses into its history table', 1;
            IF @chars < 14
                THROW 50002, 'column narrower than the 14-character placeholder n@example.test', 1;

            SET @value = CASE WHEN @chars >= 30
                THEN N'CONCAT(N''m'', LEFT(CONVERT(varchar(64), HASHBYTES(''SHA2_256'', CAST(LOWER(LTRIM(RTRIM('
                     + QUOTENAME(@col) + N'))) AS nvarchar(4000))), 2), 16), N''@example.test'')'
                ELSE N'N''n@example.test''' END;
            SET @sql = N'UPDATE ' + QUOTENAME(@schema) + N'.' + QUOTENAME(@table) +
                       N' SET ' + QUOTENAME(@col) + N' = ' + @value +
                       N' WHERE RTRIM(' + QUOTENAME(@col) + N') LIKE N''%@%''' +
                       N' AND RTRIM(' + QUOTENAME(@col) + N') NOT LIKE @shape' +
                       N' AND RTRIM(' + QUOTENAME(@col) + N') <> N''n@example.test'';';
            EXEC sp_executesql @sql, N'@shape nvarchar(200)', @shape = @shape;
            PRINT CONCAT('Scrambled ', @name, ' (', @@ROWCOUNT, ' rows)',
                         CASE WHEN @chars < 30 THEN ' - narrow column, placeholder n@example.test' ELSE '' END);
        END TRY
        BEGIN CATCH
            INSERT #scramble_failures (col, reason) VALUES (@name, ERROR_MESSAGE());
            PRINT CONCAT('ERROR: could not scramble ', @name, ': ', ERROR_MESSAGE());
        END CATCH
        FETCH NEXT FROM c INTO @schema, @table, @col, @chars, @temporal;
    END
    CLOSE c; DEALLOCATE c;
END
GO

-- 2) Defensive: drop any linked server a restore might have carried (a container should have none).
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

-- 3) Measured login (NOT sysadmin / db_owner). Serves as the "already initialised" marker for the
--    restore/bootstrap step in entrypoint.sh, which is why it comes after the scramble.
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

    -- A restored user may still carry role memberships from the source server (db_owner,
    -- db_ddladmin, custom roles...). Keep only reader and writer.
    DECLARE @role sysname, @drop nvarchar(400);
    DECLARE r CURSOR LOCAL FAST_FORWARD FOR
        SELECT rp.name
        FROM sys.database_role_members rm
        JOIN sys.database_principals rp ON rp.principal_id = rm.role_principal_id
        JOIN sys.database_principals mp ON mp.principal_id = rm.member_principal_id
        WHERE mp.name = 'calib_test' AND rp.name NOT IN ('db_datareader', 'db_datawriter');
    OPEN r; FETCH NEXT FROM r INTO @role;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @drop = N'ALTER ROLE ' + QUOTENAME(@role) + N' DROP MEMBER calib_test;';
        EXEC (@drop);
        PRINT 'Removed calib_test from role ' + @role + ' (carried over by the restore).';
        FETCH NEXT FROM r INTO @role;
    END
    CLOSE r; DEALLOCATE r;

    ALTER ROLE db_datareader ADD MEMBER calib_test;
    ALTER ROLE db_datawriter ADD MEMBER calib_test;
    GRANT EXECUTE TO calib_test;   -- run procedures, but not db_owner
    PRINT 'calib_test granted datareader + datawriter + execute (no other roles).';

    -- Explicit grants a restore carried (CONTROL, ALTER...) are not revoked automatically; say so.
    DECLARE @extra nvarchar(max) = (
        SELECT STRING_AGG(CONCAT(p.state_desc, ' ', p.permission_name, ' ON ', p.class_desc,
                                 CASE WHEN p.major_id <> 0 THEN ' ' + OBJECT_SCHEMA_NAME(p.major_id) + '.' + OBJECT_NAME(p.major_id) END), '; ')
        FROM sys.database_permissions p
        JOIN sys.database_principals dp ON dp.principal_id = p.grantee_principal_id
        WHERE dp.name = 'calib_test'
          AND NOT (p.class = 0 AND p.permission_name IN ('CONNECT', 'EXECUTE')));
    IF @extra IS NOT NULL
        PRINT 'WARN: calib_test still holds explicit permissions from the restore: ' + @extra;
END
GO

-- 4) Report any column the scramble could not handle. Last, so everything else has been applied.
IF EXISTS (SELECT 1 FROM #scramble_failures)
BEGIN
    DECLARE @msg nvarchar(2048) = (
        SELECT LEFT(STRING_AGG(CONCAT(col, ' (', reason, ')'), '; '), 1800) FROM #scramble_failures);
    SET @msg = N'Real e-mail addresses may remain in: ' + @msg;
    THROW 50004, @msg, 1;
END
GO
