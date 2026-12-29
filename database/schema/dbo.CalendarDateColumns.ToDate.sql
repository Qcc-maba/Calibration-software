/*
    Calendar-date columns become DATE                                                 MBA-1020
    ---------------------------------------------------------------------------------------------
    The product moves to UTC for moments (MBA-1020, Jira comment 39414), and a calendar day must never
    be shifted by that. These 16 columns hold days but were typed DATETIME2, so nothing stopped a
    conversion (or a screen) from treating them as moments. Measured on PROD 2026-12-29: not one of
    their values carries a time of day (OrderDetailsItems.NextCalibrationDate 7,578 values,
    CustomerReceivingDate 12,181, OrderWorkPlans.WorkPlanOpenDate 4,215, CarsToOrder.AssignDate 254, ...).

        OrderDetailsItems   ActualCalibrationDate, ActualReturnDate, CustomerReceivingDate,
                            ExpectedReturnDate, NextCalibrationDate
        OrderWorkPlans      WorkPlanOpenDate
        CarsToOrder         AssignDate
        CalibratorsToWorkPlan AssigmentDate
        CarDowntimePeriodHistory TreatmentStartDate, TreatmentEndDate
        MeasurementDevices  CalibrationDate, NextCalibration
        MeasurementDeviceRanges CalibrationDate, NextCalibration
        CustomerDevices     LastAdjustmentDate, NextCalibrationDate (days a customer types in the
                            portal; empty on PROD 2026-12-29)

    Two indexes hold some of them and are dropped and recreated exactly as they were (identical on
    STAGE and PROD, 2026-12-29; no foreign key references either):
        PK_CarsToOrder            CLUSTERED (AssignDate, OrderWorkPlanId, CarId, CreatedDate)
        IX_OrderDetailsItems_SERN (SERN) INCLUDE (Doc, ActualCalibrationDate, NextCalibrationDate,
                                  IsDeleted, IsCancelled) WHERE SERN IS NOT NULL
    Nullability is kept. The stg landing table stg.stg_Orders is left as it is (SSIS writes it).

    Refuses when any value has a time of day: that value would lose it, so look at it first.
    Dry run by default (@Apply = 0). Idempotent: a column already DATE is skipped, and the indexes are
    only touched when a column inside them still has to change. One transaction.
    Deploy order: after the procedures of MBA-1020 (they no longer write times into these columns).
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @Apply BIT = 0;

DECLARE @Cols TABLE (Seq INT IDENTITY, TableName SYSNAME, ColumnName SYSNAME, CurrentType SYSNAME NULL,
                     IsNullable BIT NULL, ValuesWithTime INT NULL, InIndex SYSNAME NULL);
INSERT @Cols (TableName, ColumnName, InIndex)
VALUES (N'OrderDetailsItems', N'ActualCalibrationDate', N'IX_OrderDetailsItems_SERN'),
       (N'OrderDetailsItems', N'ActualReturnDate', NULL),
       (N'OrderDetailsItems', N'CustomerReceivingDate', NULL),
       (N'OrderDetailsItems', N'ExpectedReturnDate', NULL),
       (N'OrderDetailsItems', N'NextCalibrationDate', N'IX_OrderDetailsItems_SERN'),
       (N'OrderWorkPlans', N'WorkPlanOpenDate', NULL),
       (N'CarsToOrder', N'AssignDate', N'PK_CarsToOrder'),
       (N'CalibratorsToWorkPlan', N'AssigmentDate', NULL),
       (N'CarDowntimePeriodHistory', N'TreatmentStartDate', NULL),
       (N'CarDowntimePeriodHistory', N'TreatmentEndDate', NULL),
       (N'MeasurementDevices', N'CalibrationDate', NULL),
       (N'MeasurementDevices', N'NextCalibration', NULL),
       (N'MeasurementDeviceRanges', N'CalibrationDate', NULL),
       (N'MeasurementDeviceRanges', N'NextCalibration', NULL),
       (N'CustomerDevices', N'LastAdjustmentDate', NULL),
       (N'CustomerDevices', N'NextCalibrationDate', NULL);

UPDATE x SET CurrentType = TYPE_NAME(c.user_type_id), IsNullable = c.is_nullable
FROM @Cols AS x
JOIN sys.columns AS c ON c.object_id = OBJECT_ID(N'dbo.' + x.TableName) AND c.name = x.ColumnName;

IF EXISTS (SELECT 1 FROM @Cols WHERE CurrentType IS NULL)
BEGIN
    SELECT Missing = TableName + N'.' + ColumnName FROM @Cols WHERE CurrentType IS NULL;
    THROW 51000, 'A listed column does not exist here. Nothing was changed.', 1;
END;

/* values that would lose a time of day */
DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Cols), @Sql NVARCHAR(MAX), @Count INT;
WHILE @i <= @n
BEGIN
    SELECT @Sql = N'SELECT @c = COUNT(*) FROM dbo.' + QUOTENAME(TableName) + N' WHERE ' + QUOTENAME(ColumnName)
                + N' IS NOT NULL AND CAST(' + QUOTENAME(ColumnName) + N' AS TIME) <> ''00:00'''
    FROM @Cols WHERE Seq = @i AND CurrentType <> 'date';
    IF @@ROWCOUNT = 1
    BEGIN
        EXEC sys.sp_executesql @Sql, N'@c INT OUTPUT', @c = @Count OUTPUT;
        UPDATE @Cols SET ValuesWithTime = @Count WHERE Seq = @i;
    END;
    SET @i += 1;
END;

SELECT Mode = CASE WHEN @Apply = 1 THEN 'APPLY' ELSE 'DRY RUN' END,
       [Column] = TableName + N'.' + ColumnName, CurrentType, IsNullable, ValuesWithTime,
       Action = CASE WHEN CurrentType = 'date' THEN 'already DATE' ELSE 'to DATE' END, InIndex
FROM @Cols ORDER BY Seq;

IF EXISTS (SELECT 1 FROM @Cols WHERE ValuesWithTime > 0)
    THROW 51001, 'Some values carry a time of day and would lose it. Look at them first. Nothing was changed.', 1;

IF @Apply = 1 AND EXISTS (SELECT 1 FROM @Cols WHERE CurrentType <> 'date')
BEGIN
    BEGIN TRANSACTION;

    DECLARE @RebuildPk BIT = IIF(EXISTS (SELECT 1 FROM @Cols WHERE InIndex = N'PK_CarsToOrder' AND CurrentType <> 'date'), 1, 0);
    DECLARE @RebuildIx BIT = IIF(EXISTS (SELECT 1 FROM @Cols WHERE InIndex = N'IX_OrderDetailsItems_SERN' AND CurrentType <> 'date'), 1, 0);

    IF @RebuildIx = 1 AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.OrderDetailsItems') AND name = N'IX_OrderDetailsItems_SERN')
        DROP INDEX IX_OrderDetailsItems_SERN ON dbo.OrderDetailsItems;
    IF @RebuildPk = 1 AND EXISTS (SELECT 1 FROM sys.key_constraints WHERE name = N'PK_CarsToOrder')
        ALTER TABLE dbo.CarsToOrder DROP CONSTRAINT PK_CarsToOrder;

    SET @i = 1;
    WHILE @i <= @n
    BEGIN
        SELECT @Sql = N'ALTER TABLE dbo.' + QUOTENAME(TableName) + N' ALTER COLUMN ' + QUOTENAME(ColumnName)
                    + N' DATE ' + IIF(IsNullable = 1, N'NULL', N'NOT NULL') + N';'
        FROM @Cols WHERE Seq = @i AND CurrentType <> 'date';
        IF @@ROWCOUNT = 1 EXEC sys.sp_executesql @Sql;
        SET @i += 1;
    END;

    IF @RebuildPk = 1
        ALTER TABLE dbo.CarsToOrder ADD CONSTRAINT PK_CarsToOrder
            PRIMARY KEY CLUSTERED (AssignDate, OrderWorkPlanId, CarId, CreatedDate);
    IF @RebuildIx = 1
        CREATE NONCLUSTERED INDEX IX_OrderDetailsItems_SERN ON dbo.OrderDetailsItems (SERN)
            INCLUDE (Doc, ActualCalibrationDate, NextCalibrationDate, IsDeleted, IsCancelled)
            WHERE SERN IS NOT NULL;

    COMMIT;

    SELECT Result = 'APPLIED', [Column] = x.TableName + N'.' + x.ColumnName, NowType = TYPE_NAME(c.user_type_id), NowNullable = c.is_nullable
    FROM @Cols AS x JOIN sys.columns AS c ON c.object_id = OBJECT_ID(N'dbo.' + x.TableName) AND c.name = x.ColumnName
    ORDER BY x.Seq;
END;
GO
