/*
    DF_UtcDefaults: every server-clock column default becomes UTC                    MBA-1020
    ---------------------------------------------------------------------------------------------
    The product stores moments in UTC (MBA-1020, Jira comment 39414). On 2026-12-29 PROD had 60
    defaults outside the retired etl schema written with GETDATE() / SYSDATETIME(), the server's
    local time (Jerusalem on STAGE and PROD), and 28 with SYSUTCDATETIME(). 52 of those 60 tables have
    no .table.sql in the repo, so the defaults are swapped here, by what they ARE rather than by name:
    the names differ between STAGE and PROD (50 of the 60 are system-named, DF__Table__Col__hash).

    - A DATETIME2/DATETIME column gets DEFAULT (SYSUTCDATETIME()).
    - A DATE column (MeasurementDevicesToOrderHeaders.AssigmentDate) is a calendar day: it gets
      the lab's day: the body of dbo.fnIsraelToday written inline, so the constraint does not depend on
      the function and redeploying or dropping the function is never blocked by it.
    - Each constraint keeps its name, so nothing that names it breaks. Compare-Schema.ps1 compares
      defaults by content, so STAGE and PROD match afterwards.
    - etl.* is left alone: the schema is retired (MBA-1001) and empty.

    The defaults only matter for rows inserted without the column; the procedures that set these
    columns themselves were changed in the same ticket. Converting the rows already stored is
    database/data/Convert-LocalTimesToUtc.sql, run in the same release: until then a table mixes both.

    Dry run by default: @Apply = 0 lists what would change. Idempotent: a second run lists nothing.
*/
SET NOCOUNT ON;
DECLARE @Apply BIT = 0;

DECLARE @Todo TABLE (Seq INT IDENTITY, SchemaName SYSNAME, TableName SYSNAME, ColumnName SYSNAME,
                     ConstraintName SYSNAME, TypeName SYSNAME, OldDefinition NVARCHAR(4000), NewDefinition NVARCHAR(200));

INSERT @Todo (SchemaName, TableName, ColumnName, ConstraintName, TypeName, OldDefinition, NewDefinition)
SELECT s.name, t.name, c.name, dc.name, TYPE_NAME(c.user_type_id), dc.definition,
       CASE WHEN TYPE_NAME(c.user_type_id) = 'date' THEN N'(CAST(SYSUTCDATETIME() AT TIME ZONE ''UTC'' AT TIME ZONE ''Israel Standard Time'' AS DATE))' ELSE N'(SYSUTCDATETIME())' END
FROM sys.default_constraints AS dc
JOIN sys.tables  AS t ON t.object_id = dc.parent_object_id
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
JOIN sys.columns AS c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id
WHERE s.name <> 'etl'
  AND (   REPLACE(REPLACE(LOWER(dc.definition), ' ', ''), '(', '') LIKE '%getdate)%'
       OR REPLACE(REPLACE(LOWER(dc.definition), ' ', ''), '(', '') LIKE '%sysdatetime)%'
       OR LOWER(dc.definition) LIKE '%current_timestamp%');

IF @Apply = 1
BEGIN
    DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Todo), @Sql NVARCHAR(MAX);
    BEGIN TRANSACTION;
    WHILE @i <= @n
    BEGIN
        SELECT @Sql = N'ALTER TABLE ' + QUOTENAME(SchemaName) + N'.' + QUOTENAME(TableName)
                    + N' DROP CONSTRAINT ' + QUOTENAME(ConstraintName) + N'; '
                    + N'ALTER TABLE ' + QUOTENAME(SchemaName) + N'.' + QUOTENAME(TableName)
                    + N' ADD CONSTRAINT ' + QUOTENAME(ConstraintName) + N' DEFAULT ' + NewDefinition
                    + N' FOR ' + QUOTENAME(ColumnName) + N';'
        FROM @Todo WHERE Seq = @i;
        EXEC sys.sp_executesql @Sql;
        SET @i += 1;
    END;
    COMMIT;
END;

SELECT Mode = CASE WHEN @Apply = 1 THEN 'APPLIED' ELSE 'DRY RUN' END,
       [Table] = SchemaName + '.' + TableName, ColumnName, TypeName, ConstraintName, OldDefinition, NewDefinition
FROM @Todo ORDER BY SchemaName, TableName, ColumnName;
GO
