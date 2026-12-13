/*
    Special care - drop the column, its foreign key and the read procedure                  MBA-940
    ---------------------------------------------------------------------------------------------
    The special-care feature never got data. This removes what is left of it from the database:
      - dbo.GetAssignedSpecialCaresForOrders (no caller in any repo);
      - FK_OrderDetails_SpecialCareTypeId (OrderDetails -> Statuses);
      - dbo.OrderDetails.SpecialCareTypeId.

    Why dropping is safe (measured 2026-12-13):
      - OrderDetails.SpecialCareTypeId is NULL on every row: STAGE 0 of 8,027, PROD 0 of 16,718.
      - Priority's vwGetOrders_WorkPlan_Full_new returns it as a constant NULL, so no value can
        ever arrive through the order sync.
      - Apart from the foreign key, no index, user statistic, default, check, computed column or
        schema-bound object uses it. Its auto-created statistic is dropped with the column.

    NOT dropped here: stg.stg_Orders.SpecialCareTypeId. The SSIS package that loads stg_Orders
    from the Priority view maps that column, and the package is not in any repo. Dropping it would
    fail the hourly order load. It can go once the package (and, optionally, the view) stop
    carrying it - a separate change.

    Order (doing a step early breaks screens):
      1. The app stops sending the filter parameter, reading the special-care columns and sorting
         by them (coordinator orders screen, packing screen).
      2. Deploy the MBA-940 versions of GetWorkPlanData (GetWorkPlanData.MbaReportNumber.sql),
         GetDevicesUngroupedByOrder, GetDevicesUngroupedByOrderV2, CreateOrderDetails and
         stg.MergeOrdersData.
      3. Run this script, first with @Apply = 0.

    Before the drop, the script refuses when anything still uses the feature:
      - a module whose text mentions SpecialCare, other than the procedure this script drops.
        A text search, not dependencies, because GetWorkPlanData builds its query as dynamic SQL.
      - an index, a statistic created by hand, another foreign key, a default, a check, a computed
        column, or a schema-bound object on the column.

    During the drop (@Apply = 1, one transaction):
      1. Any non-NULL values are copied to dbo.Backup_OrderDetails_SpecialCareTypeId_<yyyymmdd>.
         Nothing is created when the column is empty (expected on both servers).
      2. The procedure, the foreign key and the column are dropped.
      3. Every module that references dbo.OrderDetails is refreshed (sp_refreshsqlmodule). One that
         fails rolls the whole transaction back.

    @Apply = 0 (default) reports and changes nothing. It also refreshes the modules of step 3 inside
    a transaction it rolls back, so a module that is already broken shows up before the apply run
    (review of PR #126). Replayable: once everything is gone it says
    so and stops.

    Rollback:
      ALTER TABLE dbo.OrderDetails ADD SpecialCareTypeId INT NULL;
      ALTER TABLE dbo.OrderDetails WITH CHECK ADD CONSTRAINT FK_OrderDetails_SpecialCareTypeId
          FOREIGN KEY (SpecialCareTypeId) REFERENCES dbo.Statuses (StatusId);
      copy values back from the backup table (if one was created), redeploy
      database/_rollback/BOTH.dbo.GetAssignedSpecialCaresForOrders.before-MBA-940.sql and the
      previous versions of the five procedures.
*/
DECLARE @Apply BIT = 0;

SET NOCOUNT ON;

IF COL_LENGTH('dbo.OrderDetails', 'SpecialCareTypeId') IS NULL
   AND OBJECT_ID(N'dbo.GetAssignedSpecialCaresForOrders', N'P') IS NULL
BEGIN
    SELECT Outcome = 'Already dropped';
    RETURN;
END;

DECLARE @ColumnId INT = COLUMNPROPERTY(OBJECT_ID(N'dbo.OrderDetails'), N'SpecialCareTypeId', 'ColumnId');

/* The values that would be lost (they go to the backup table on @Apply = 1). */
IF @ColumnId IS NOT NULL
    EXEC sys.sp_executesql N'
        SELECT OrderDetailId, OrderWorkPlanId, SpecialCareTypeId
        FROM dbo.OrderDetails
        WHERE SpecialCareTypeId IS NOT NULL
        ORDER BY OrderDetailId;';

DECLARE @Blockers TABLE (Blocker NVARCHAR(400) NOT NULL);

/* 1. Modules that still mention the feature. */
INSERT @Blockers (Blocker)
SELECT N'module ' + QUOTENAME(OBJECT_SCHEMA_NAME(m.object_id)) + N'.' + QUOTENAME(OBJECT_NAME(m.object_id))
FROM sys.sql_modules AS m
WHERE m.definition LIKE N'%SpecialCare%'
  AND m.object_id <> ISNULL(OBJECT_ID(N'dbo.GetAssignedSpecialCaresForOrders'), 0);

/* 2. Objects that make DROP COLUMN fail (the one known foreign key is dropped by name). */
IF @ColumnId IS NOT NULL
    INSERT @Blockers (Blocker)
    SELECT N'index ' + i.name
    FROM sys.index_columns AS ic
    JOIN sys.indexes AS i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
    WHERE ic.object_id = OBJECT_ID(N'dbo.OrderDetails') AND ic.column_id = @ColumnId
    UNION ALL
    SELECT N'statistic ' + s.name
    FROM sys.stats_columns AS sc
    JOIN sys.stats AS s ON s.object_id = sc.object_id AND s.stats_id = sc.stats_id
    WHERE sc.object_id = OBJECT_ID(N'dbo.OrderDetails') AND sc.column_id = @ColumnId
      AND s.user_created = 1
    UNION ALL
    SELECT N'foreign key ' + OBJECT_NAME(fkc.constraint_object_id)
    FROM sys.foreign_key_columns AS fkc
    WHERE fkc.parent_object_id = OBJECT_ID(N'dbo.OrderDetails') AND fkc.parent_column_id = @ColumnId
      AND OBJECT_NAME(fkc.constraint_object_id) <> N'FK_OrderDetails_SpecialCareTypeId'
    UNION ALL
    SELECT N'default ' + dc.name
    FROM sys.default_constraints AS dc
    WHERE dc.parent_object_id = OBJECT_ID(N'dbo.OrderDetails') AND dc.parent_column_id = @ColumnId
    UNION ALL
    SELECT N'check ' + cc.name
    FROM sys.check_constraints AS cc
    WHERE cc.parent_object_id = OBJECT_ID(N'dbo.OrderDetails')
      AND (cc.parent_column_id = @ColumnId OR cc.definition LIKE N'%SpecialCareTypeId%')
    UNION ALL
    SELECT N'computed column ' + c.name
    FROM sys.computed_columns AS c
    WHERE c.object_id = OBJECT_ID(N'dbo.OrderDetails') AND c.definition LIKE N'%SpecialCareTypeId%'
    UNION ALL
    SELECT N'schema-bound ' + OBJECT_SCHEMA_NAME(d.referencing_id) + N'.' + OBJECT_NAME(d.referencing_id)
    FROM sys.sql_expression_dependencies AS d
    WHERE d.referenced_id = OBJECT_ID(N'dbo.OrderDetails')
      AND d.is_schema_bound_reference = 1
      AND d.referenced_minor_id = @ColumnId;

IF EXISTS (SELECT 1 FROM @Blockers)
BEGIN
    SELECT StillUsedBy = Blocker FROM @Blockers ORDER BY Blocker;
    THROW 51000, 'Special care is still in use (listed above). Deploy the MBA-940 versions of the five procedures first, after the app change.', 1;
END;

/* Modules to refresh after the drop: every module that references the table. */
DECLARE @Modules TABLE (QualifiedName NVARCHAR(300) PRIMARY KEY);
INSERT @Modules (QualifiedName)
SELECT DISTINCT QUOTENAME(OBJECT_SCHEMA_NAME(m.object_id)) + N'.' + QUOTENAME(OBJECT_NAME(m.object_id))
FROM sys.sql_expression_dependencies AS d
JOIN sys.sql_modules AS m ON m.object_id = d.referencing_id
WHERE d.referenced_id = OBJECT_ID(N'dbo.OrderDetails')
  AND m.is_schema_bound = 0
  AND m.object_id <> ISNULL(OBJECT_ID(N'dbo.GetAssignedSpecialCaresForOrders'), 0);

DECLARE @Name NVARCHAR(300);
DECLARE @Refreshed INT = 0;
DECLARE @Broken TABLE (Module NVARCHAR(300) NOT NULL, Error NVARCHAR(4000) NOT NULL);

IF @Apply = 0
BEGIN
    /* Refresh the same modules now, before any drop, and roll back. A module that is already broken
       for another reason would roll back the apply run; this names it first. */
    BEGIN TRAN;
    DECLARE DryCursor CURSOR LOCAL FAST_FORWARD FOR SELECT QualifiedName FROM @Modules ORDER BY QualifiedName;
    OPEN DryCursor;
    FETCH NEXT FROM DryCursor INTO @Name;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            EXEC sys.sp_refreshsqlmodule @name = @Name;
            SET @Refreshed += 1;
        END TRY
        BEGIN CATCH
            INSERT @Broken VALUES (@Name, ERROR_MESSAGE());
            IF XACT_STATE() = -1 BREAK;
        END CATCH;
        FETCH NEXT FROM DryCursor INTO @Name;
    END;
    CLOSE DryCursor;
    DEALLOCATE DryCursor;
    IF XACT_STATE() <> 0 ROLLBACK;

    IF EXISTS (SELECT 1 FROM @Broken)
    BEGIN
        SELECT AlreadyBroken = Module, Error FROM @Broken ORDER BY Module;
        THROW 51000, 'These modules fail to refresh even before the drop (listed above); fix or drop them first, or the apply run will roll back.', 1;
    END;

    SELECT Outcome = 'Would drop GetAssignedSpecialCaresForOrders, FK_OrderDetails_SpecialCareTypeId and OrderDetails.SpecialCareTypeId (dry run, nothing changed)',
           ModulesThatRefresh = @Refreshed;
    RETURN;
END;

/* ---- Apply ---------------------------------------------------------------------------------- */
DECLARE @BackupName SYSNAME = N'Backup_OrderDetails_SpecialCareTypeId_' + CONVERT(NCHAR(8), GETDATE(), 112);
DECLARE @Sql NVARCHAR(MAX);
DECLARE @HasValues BIT = 0;

BEGIN TRY
    BEGIN TRAN;

    /* 1. Backup, only when there is something to keep. */
    IF @ColumnId IS NOT NULL
        EXEC sys.sp_executesql
             N'SELECT @HasValues = IIF(EXISTS (SELECT 1 FROM dbo.OrderDetails WHERE SpecialCareTypeId IS NOT NULL), 1, 0);',
             N'@HasValues BIT OUTPUT', @HasValues = @HasValues OUTPUT;

    IF @HasValues = 1
    BEGIN
        IF OBJECT_ID(N'dbo.' + @BackupName, N'U') IS NOT NULL
            THROW 51000, 'The backup table for today already exists; check it before running again.', 1;

        SET @Sql = N'SELECT OrderDetailId, OrderWorkPlanId, SpecialCareTypeId, BackedUpAt = SYSDATETIME()
                     INTO dbo.' + QUOTENAME(@BackupName) + N'
                     FROM dbo.OrderDetails
                     WHERE SpecialCareTypeId IS NOT NULL;';
        EXEC sys.sp_executesql @Sql;
    END;

    /* 2. Drop. */
    IF OBJECT_ID(N'dbo.GetAssignedSpecialCaresForOrders', N'P') IS NOT NULL
        EXEC sys.sp_executesql N'DROP PROCEDURE dbo.GetAssignedSpecialCaresForOrders;';

    IF OBJECT_ID(N'dbo.FK_OrderDetails_SpecialCareTypeId', N'F') IS NOT NULL
        EXEC sys.sp_executesql N'ALTER TABLE dbo.OrderDetails DROP CONSTRAINT FK_OrderDetails_SpecialCareTypeId;';

    IF @ColumnId IS NOT NULL
        EXEC sys.sp_executesql N'ALTER TABLE dbo.OrderDetails DROP COLUMN SpecialCareTypeId;';

    /* 3. Refresh every module that references the table; one that still uses the column fails. */
    DECLARE RefreshCursor CURSOR LOCAL FAST_FORWARD FOR SELECT QualifiedName FROM @Modules ORDER BY QualifiedName;
    OPEN RefreshCursor;
    FETCH NEXT FROM RefreshCursor INTO @Name;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            EXEC sys.sp_refreshsqlmodule @name = @Name;
            SET @Refreshed += 1;
        END TRY
        BEGIN CATCH
            INSERT @Broken VALUES (@Name, ERROR_MESSAGE());
            IF XACT_STATE() = -1 BREAK;   -- the transaction can no longer commit
        END CATCH;
        FETCH NEXT FROM RefreshCursor INTO @Name;
    END;
    CLOSE RefreshCursor;
    DEALLOCATE RefreshCursor;

    IF EXISTS (SELECT 1 FROM @Broken)
    BEGIN
        IF XACT_STATE() <> 0 ROLLBACK;
        SELECT Module, Error FROM @Broken ORDER BY Module;
        THROW 51000, 'A module failed to refresh after the drop (listed above); everything was rolled back.', 1;
    END;

    IF COL_LENGTH('dbo.OrderDetails', 'SpecialCareTypeId') IS NOT NULL
       OR OBJECT_ID(N'dbo.GetAssignedSpecialCaresForOrders', N'P') IS NOT NULL
        THROW 51000, 'Drop did not take effect.', 1;

    COMMIT;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK;
    THROW;
END CATCH;

SELECT Outcome = 'Dropped GetAssignedSpecialCaresForOrders, FK_OrderDetails_SpecialCareTypeId and OrderDetails.SpecialCareTypeId',
       ModulesRefreshed = @Refreshed,
       BackupTable = IIF(@HasValues = 1, N'dbo.' + @BackupName, N'(none, the column was empty)');
GO
