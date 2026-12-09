/*
  MBA-1064: drop five one-off backup tables from STAGE (Calibrator).

  Why: after the 29.Nov.2026 release they are the largest part of the schema gate's noise -
  77 STAGE-only columns in database/Compare-Schema.ps1 - and nothing reads them. Measured on
  STAGE 2026-11-29: no foreign key, no trigger, no sql_expression_dependency on any of them.
  The only module that names one is a comment in dbo.AssignMeasurmentPointsToCalibrationCycle.
  None exists on PROD (they were made by STAGE-only data fixes), so this script refuses
  anywhere but Calibrator.

    table                                             rows   made by
    dbo._bak_MBA522_JunkPoints_20261116                 24   MBA-522 junk order-line points
    dbo._bak_MBA522_DupCyclePoints_20261116              3   MBA-522 duplicate cycle points
    dbo._bak_MBA522_DupOrderLinePoints_20261116         12   MBA-522 duplicate order-line points
    dbo.Backup_OrderDetailsItems_ControllerType_20261116 5   MBA-980 DropControllerType.sql
    dbo.Backup_OrderDetailsItems_Calibrator_20260906    19   2026-09-06 report-number fix

  KEPT on purpose: dbo.CustomerContacts_PortalIdentityBackup_20260907, the undo copy for
  database/diagnostics/Fix-Portal-Identity-Philips.sql, which still awaits a decision.

  Guards, all checked before anything is dropped:
    - the database must be Calibrator;
    - each table that still exists must hold exactly the row count above. A different count
      means someone used the table since it was measured: stop and find out, do not drop.
  A table that is already gone is reported and skipped, so a second run is a no-op.

  "Referenced" means a foreign key, a trigger, a synonym, or a module dependency - resolved, or by name
  when SQL Server left it unresolved. Dynamic SQL cannot be seen by any catalog check.

  @Apply = 0 (default) reports the plan and drops nothing. @Apply = 1 counts, checks and drops inside one
  transaction, holding an exclusive lock on each table from its count to its DROP.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @Apply BIT = 0;

IF DB_NAME() <> N'Calibrator'
    THROW 51064, 'MBA-1064: this script runs on STAGE (Calibrator) only. Nothing was dropped.', 1;

DECLARE @Plan TABLE (
    TableName    SYSNAME NOT NULL PRIMARY KEY,
    ExpectedRows BIGINT  NOT NULL,
    ActualRows   BIGINT  NULL,      -- NULL = the table does not exist
    Action       NVARCHAR(40) NULL
);
INSERT INTO @Plan (TableName, ExpectedRows) VALUES
    (N'_bak_MBA522_JunkPoints_20261116',                  24),
    (N'_bak_MBA522_DupCyclePoints_20261116',               3),
    (N'_bak_MBA522_DupOrderLinePoints_20261116',          12),
    (N'Backup_OrderDetailsItems_ControllerType_20261116',  5),
    (N'Backup_OrderDetailsItems_Calibrator_20260906',     19);

-- Exact row counts (COUNT(*), not sys.partitions) through dynamic SQL, one table at a time.
-- With @Apply = 1 the transaction opens here and each count takes TABLOCKX + HOLDLOCK, so no row can be
-- written between the count and the DROP (PR #97 review): what is counted is exactly what is dropped.
IF @Apply = 1 BEGIN TRANSACTION;

DECLARE @Name SYSNAME, @Sql NVARCHAR(MAX), @Rows BIGINT;
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT TableName FROM @Plan;
OPEN c;
FETCH NEXT FROM c INTO @Name;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF OBJECT_ID(N'dbo.' + QUOTENAME(@Name), N'U') IS NOT NULL
    BEGIN
        SET @Sql = N'SELECT @r = COUNT_BIG(*) FROM dbo.' + QUOTENAME(@Name)
                 + CASE WHEN @Apply = 1 THEN N' WITH (TABLOCKX, HOLDLOCK)' ELSE N'' END + N';';
        EXEC sys.sp_executesql @Sql, N'@r BIGINT OUTPUT', @r = @Rows OUTPUT;
        UPDATE @Plan SET ActualRows = @Rows WHERE TableName = @Name;
    END
    FETCH NEXT FROM c INTO @Name;
END
CLOSE c; DEALLOCATE c;

UPDATE @Plan SET Action = CASE
    WHEN ActualRows IS NULL         THEN N'skip - already gone'
    WHEN ActualRows <> ExpectedRows THEN N'REFUSE - row count changed'
    WHEN @Apply = 1                 THEN N'drop'
    ELSE                                 N'would drop (dry run)' END;

-- Something is pointing at one of them now (it was not on 2026-11-29): refuse as well.
UPDATE p SET Action = N'REFUSE - referenced by ' + ref.what
FROM @Plan p
CROSS APPLY (SELECT TOP 1 what FROM (
        SELECT N'a foreign key' AS what FROM sys.foreign_keys f
         WHERE f.referenced_object_id = OBJECT_ID(N'dbo.' + QUOTENAME(p.TableName))
            OR f.parent_object_id     = OBJECT_ID(N'dbo.' + QUOTENAME(p.TableName))
        UNION ALL
        SELECT N'a module' FROM sys.sql_expression_dependencies d
         WHERE d.referenced_id = OBJECT_ID(N'dbo.' + QUOTENAME(p.TableName))
            -- referenced_id is NULL for a schema-unqualified or caller-dependent reference: match the name too.
            OR (d.referenced_entity_name COLLATE DATABASE_DEFAULT = p.TableName
                AND ISNULL(d.referenced_schema_name, N'dbo') = N'dbo'
                AND d.referenced_database_name IS NULL)
        UNION ALL
        SELECT N'a synonym' FROM sys.synonyms s
         WHERE OBJECT_ID(s.base_object_name) = OBJECT_ID(N'dbo.' + QUOTENAME(p.TableName))
        UNION ALL
        SELECT N'a trigger' FROM sys.triggers t
         WHERE t.parent_id = OBJECT_ID(N'dbo.' + QUOTENAME(p.TableName))) x) ref
WHERE p.ActualRows IS NOT NULL;

IF EXISTS (SELECT 1 FROM @Plan WHERE Action LIKE N'REFUSE%')
BEGIN
    IF @@TRANCOUNT > 0 ROLLBACK;
    SELECT TableName, ExpectedRows, ActualRows, Action FROM @Plan ORDER BY TableName;
    THROW 51065, 'MBA-1064: a table failed its check (see the plan rows). Nothing was dropped.', 1;
END

IF @Apply = 1
BEGIN
    -- The transaction (and the table locks) opened before the counts.
    DECLARE d CURSOR LOCAL FAST_FORWARD FOR SELECT TableName FROM @Plan WHERE Action = N'drop';
    OPEN d;
    FETCH NEXT FROM d INTO @Name;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Sql = N'DROP TABLE dbo.' + QUOTENAME(@Name) + N';';
        EXEC sys.sp_executesql @Sql;
        FETCH NEXT FROM d INTO @Name;
    END
    CLOSE d; DEALLOCATE d;
    COMMIT;
END

-- The kept table must still be there, whatever happened above.
SELECT TableName, ExpectedRows, ActualRows, Action,
       CASE WHEN OBJECT_ID(N'dbo.' + QUOTENAME(TableName), N'U') IS NULL THEN N'gone' ELSE N'present' END AS NowOnServer,
       CASE WHEN OBJECT_ID(N'dbo.CustomerContacts_PortalIdentityBackup_20260907', N'U') IS NULL
            THEN N'MISSING' ELSE N'kept' END AS PhilipsBackup
FROM @Plan
ORDER BY TableName;
