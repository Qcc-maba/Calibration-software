/*
    Convert-LocalTimesToUtc: the stored local moments become UTC                      MBA-1020
    ---------------------------------------------------------------------------------------------
    The product stores moments in UTC (MBA-1020, Jira comments 39414 / 39419). Until this release the
    procedures stamped most columns with GETDATE() / SYSDATETIME(): Israel wall-clock time, because the
    AWS server runs in Jerusalem time (measured 2026-12-29 on STAGE and PROD). This script converts
    those stored values once, so that every moment column holds UTC.

    WHAT IS CONVERTED: exactly the 135 columns in @Convert (union of STAGE and PROD, 2026-12-29), each
    value v -> v AT TIME ZONE 'Israel Standard Time' -> UTC, keeping the column's own type. Winter values
    move back 2 hours, summer values 3. Placeholders are not moments and stay as they are: anything
    before 1900-01-02 (1900-01-01 is used as "none", e.g. MainCategories.UpdatedAt) or from 2999-12-31
    on (Priority's "never" is 3000-12-31). A value in the hour that repeats when the clocks go back
    (last Sunday of October, 01:00-02:00) is read as its first pass; the second pass cannot be told
    apart. A value in the hour skipped in spring is moved forward first (as dbo.fnIsraelToUtc).

    WHAT IS LEFT ALONE, and why, is @Keep. A column on this server in NEITHER list stops the script
    before anything is written: a column added later must be classified, never guessed.
        - already UTC (SYSUTCDATETIME writers / defaults, *Utc names);
        - station wall-clock kept on purpose next to its UTC twin (ScanTimeLocal, ReadingTimeLocal);
        - MeasurementDevicesCorrections.CreatedDate: kyulan's DateAdded, the SSIS package's watermark,
          compared with kyulan's local values (see stg.MergeMeasurementDevicesCorrection);
        - calendar days (database/schema/dbo.CalendarDateColumns.ToDate.sql makes most of them DATE);
        - backup copies.

    NEVER TWICE: every converted column is recorded in dbo.TimeZoneConversionLog (created here if
    missing) in the same transaction as its UPDATE, and a column already recorded is skipped. A second
    run converts nothing. Do not delete rows from that table.

    ONE WINDOW, IN THIS ORDER (a table must not hold both conventions):
        1. Stop the writers: the SQL Agent jobs of this database (Priority status, customer devices,
           packing, sender) and the SSIS sync; on STAGE tell the testers, on PROD the app is not in use
           before the February 2027 rollout.
        2. Deploy the MBA-1020 helpers, then this script with @Apply = 1, then at once the procedures,
           constraints/DF_UtcDefaults.sql and schema/dbo.CalendarDateColumns.ToDate.sql. Where
           dbo.usp_SyncHealthCheck exists (PROD), redeploy DBA/sql/02_usp_SyncHealthCheck.sql too: it
           measures freshness against "now", which is UTC from this release on.
        3. Deploy the app (it reads and writes UTC from this release on). Restart the jobs.
    A row written by an old procedure between steps 2a and 2b stays local; keep that gap to minutes.

    Triggers: dbo.trCustomerDevices_PriorityOwned refuses changes to CustomerDevices.SourceUpdatedAt
    unless the session says it is the Priority refresh; the script sets that session key while it
    converts CustomerDevices and clears it afterwards. No other table has a trigger (2026-12-29).

    The undo notes in database/data/Retire-DuplicateMeasurementDevices.sql and
    Merge-SuffixedMeasurementDevices.sql match RemoveDate = '<RunStamp>': after this script that stamp
    is the printed RunStamp converted to UTC (2 or 3 hours earlier).

    Dry run by default (@Apply = 0): one row per column with the rows it would change and a sample.
    Each table is converted in its own transaction, except tables joined by a foreign key over a
    converted column (a cycle and its markers, remarks and measurement points), which are converted
    together, keys re-validated WITH CHECK before the commit. A failure stops the script with the
    groups before it done and logged, so the next run carries on from there.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @Apply BIT = 0;

IF OBJECT_ID(N'dbo.TimeZoneConversionLog', N'U') IS NULL AND @Apply = 1
    CREATE TABLE dbo.TimeZoneConversionLog
    (
        TableName     SYSNAME      NOT NULL,
        ColumnName    SYSNAME      NOT NULL,
        RowsConverted INT          NOT NULL,
        ConvertedAt   DATETIME2(3) NOT NULL CONSTRAINT DF_TimeZoneConversionLog_ConvertedAt DEFAULT (SYSUTCDATETIME()),
        ConvertedBy   SYSNAME      NOT NULL CONSTRAINT DF_TimeZoneConversionLog_ConvertedBy DEFAULT (SUSER_SNAME()),
        CONSTRAINT PK_TimeZoneConversionLog PRIMARY KEY (TableName, ColumnName)
    );

DECLARE @Convert TABLE (TableName SYSNAME COLLATE DATABASE_DEFAULT, ColumnName SYSNAME COLLATE DATABASE_DEFAULT, PRIMARY KEY (TableName, ColumnName));
INSERT @Convert (TableName, ColumnName)
VALUES (N'AdditionalEquipmentForOrderDetailsItems', N'CreateDate'), (N'AdditionalEquipmentForOrderDetailsItems', N'UpdatedDate'), (N'CalendarEvents', N'CreatedDate'),
       (N'CalendarEvents', N'EndDate'), (N'CalendarEvents', N'StartDate'), (N'CalendarEvents', N'UpdatedDate'),
       (N'CalendarEventsToParticipants', N'CreatedDate'), (N'CalendarEventsToParticipants', N'UpdatedDate'), (N'CalibrationCycleMarkers', N'CalibrationCycleStartDate'),
       (N'CalibrationCycleMarkers', N'CreatedDate'), (N'CalibrationCycleMarkers', N'Time1'), (N'CalibrationCycleMarkers', N'Time2'),
       (N'CalibrationCycleMarkers', N'Time3'), (N'CalibrationCycleMarkers', N'UpdatedDate'), (N'CalibrationCycles', N'CalibrationCycleEndDate'),
       (N'CalibrationCycles', N'CalibrationCycleStartDate'), (N'CalibrationCycles', N'CreatedDate'), (N'CalibrationCycles', N'UpdatedDate'),
       (N'CalibrationEnvironmentalConditions', N'CreateDate'), (N'CalibrationEnvironmentalConditions', N'UpdatedDate'), (N'CalibrationProcessComments', N'CreateDate'),
       (N'CalibrationProcessComments', N'UpdatedDate'), (N'CalibrationRemarks', N'CalibrationCycleStartDate'), (N'CalibrationRemarks', N'CreatedDate'),
       (N'CalibrationRemarks', N'UpdatedDate'), (N'CalibrationReportRevision', N'BeforeRemarksLockedDate'), (N'CalibratorCertificationAuthorities', N'CreatedDate'),
       (N'CalibratorCertificationAuthorities', N'UpdatedDate'), (N'CalibratorNotifications', N'CreatedDate'), (N'CalibratorNotifications', N'UpdatedDate'),
       (N'CalibratorsAvailability', N'CreatedDate'), (N'CalibratorsAvailability', N'UpdatedDate'), (N'CalibratorsToCertificationAuthoritiesAuthorities', N'CreatedDate'),
       (N'CalibratorsToCertificationAuthoritiesAuthorities', N'UpdatedDate'), (N'CalibratorsToWorkPlan', N'CreatedDate'), (N'CalibratorsToWorkPlan', N'UpdatedDate'),
       (N'CalibratorWorkstationSettings', N'CreateDate'), (N'CalibratorWorkstationSettings', N'UpdatedDate'), (N'CarDowntimePeriodHistory', N'CreatedDate'),
       (N'CarDowntimePeriodHistory', N'DateOfChange'), (N'Cars', N'CreateDate'), (N'Cars', N'UpdatedDate'),
       (N'CarsToEquipment', N'CreatedDate'), (N'CarsToEquipment', N'UpdatedDate'), (N'CarsToOrder', N'CreatedDate'),
       (N'CarsToOrder', N'UpdatedDate'), (N'ChannelsToSensorForCalibratoration', N'CreateDate'), (N'ChannelsToSensorForCalibratoration', N'UpdatedDate'),
       (N'ChannelsToSensorRelation', N'CreateDate'), (N'ChannelsToSensorRelation', N'UpdatedDate'), (N'ClientAccessoryOrderDetailsItems', N'CreateDate'),
       (N'ClientAccessoryOrderDetailsItems', N'UpdatedDate'), (N'COMPortSettings', N'CreateDate'), (N'COMPortSettings', N'UpdatedDate'),
       (N'ConversionParameters', N'CreatedDate'), (N'ConversionParameters', N'UpdatedDate'), (N'CustomerContacts', N'CreateDate'),
       (N'CustomerContacts', N'UpdatedDate'), (N'CustomerDevices', N'CreatedDate'), (N'CustomerDevices', N'SourceUpdatedAt'),
       (N'CustomerDevices', N'UpdatedDate'), (N'CustomerRemarks', N'CreateDate'), (N'CustomerRemarks', N'UpdatedDate'),
       (N'Customers', N'CreateDate'), (N'Customers', N'UpdatedDate'), (N'CustomerSites', N'CreateDate'),
       (N'CustomerSites', N'UpdatedDate'), (N'DeviceCorrectionSets', N'CreatedDate'), (N'MabaComments', N'CreateDate'),
       (N'MabaComments', N'UpdatedDate'), (N'MabaCommentsToOrderDetails', N'CreateDate'), (N'MabaCommentsToOrderDetails', N'UpdatedDate'),
       (N'MainCategories', N'CreatedAt'), (N'MainCategories', N'UpdatedAt'), (N'MeasurementDeviceRanges', N'CreateDate'),
       (N'MeasurementDeviceRanges', N'UpdateDate'), (N'MeasurementDevices', N'CreateDate'), (N'MeasurementDevices', N'RemoveDate'),
       (N'MeasurementDevices', N'UpdateDate'), (N'MeasurementDevicesCorrections', N'UpdatedDate'), (N'MeasurementDevicesMainClasses', N'CreatedTime'),
       (N'MeasurementDevicesMainClasses', N'UpdatedTime'), (N'MeasurementDevicesSubClass', N'CreatedDate'), (N'MeasurementDevicesSubClass', N'UpdatedDate'),
       (N'MeasurementDevicesToOrderHeaders', N'CreateDate'), (N'MeasurementDevicesToOrderHeaders', N'UpdatedDate'), (N'MeasurementDeviceUnits', N'CreatedDate'),
       (N'MeasurementDeviceUnits', N'UpdatedDate'), (N'Measurements', N'CreatedDate'), (N'Measurements', N'UpdatedDate'),
       (N'MeasurementsSpecifications', N'CreatedDate'), (N'MeasurementsSpecifications', N'UpdatedDate'), (N'MeasurementsSpecificationsToSecondCategory', N'CreateDate'),
       (N'MeasurementsSpecificationsToSecondCategory', N'UpdatedDate'), (N'MeasurementsToMeasurmentUnits', N'CreatedDate'), (N'MeasurementsToMeasurmentUnits', N'UpdatedDate'),
       (N'MeasurmentDeviceToOrderDetailsItems', N'CreateDate'), (N'MeasurmentDeviceToOrderDetailsItems', N'UpdatedDate'), (N'MeasurmentPointsToCalibrationCycles', N'CalibrationCycleStartDate'),
       (N'MeasurmentPointsToCalibrationCycles', N'CreateDate'), (N'MeasurmentPointsToCalibrationCycles', N'UpdatedDate'), (N'MeasurmentPointsToOrderDetailsItems', N'CreateDate'),
       (N'MeasurmentPointsToOrderDetailsItems', N'UpdatedDate'), (N'OrderDetails', N'CreatedDate'), (N'OrderDetails', N'UpdatedDate'),
       (N'OrderDetailsItems', N'CreatedDate'), (N'OrderDetailsItems', N'RemarksLockedDate'), (N'OrderDetailsItems', N'UpdatedDate'),
       (N'OrderItemsStatusesHistory', N'CreatedDate'), (N'OrdersProductTypes', N'CreateDate'), (N'OrdersProductTypes', N'UpdatedDate'),
       (N'OrderWorkPlans', N'CreatedDate'), (N'OrderWorkPlans', N'UpdatedDate'), (N'PackingBox', N'CreateDate'),
       (N'PackingBox', N'UpdatedDate'), (N'PackingBoxToOrderDetailsItems', N'CreateDate'), (N'PackingBoxToOrderDetailsItems', N'UpdatedDate'),
       (N'PredefinedRemarks', N'CreatedDate'), (N'PredefinedRemarks', N'UpdatedDate'), (N'PriorityCalibrationStatusLog', N'LoadedAt'),
       (N'PriorityCalibrationStatusLog', N'StatusDate'), (N'PriorityStatusOutbox', N'EventAt'), (N'SecondaryCategories', N'CreatedAt'),
       (N'SecondaryCategories', N'UpdatedAt'), (N'SensorToLoggerRelation', N'CreateDate'), (N'SensorToLoggerRelation', N'UpdatedDate'),
       (N'SpecificationReference', N'CreatedDate'), (N'SpecificationReference', N'UpdatedDate'), (N'Users', N'CreatedDate'),
       (N'Users', N'LastLoginDate'), (N'Users', N'UpdatedDate'), (N'Users', N'WelcomeEmailSentDate'),
       (N'UserSensorTablePreferences', N'UpdatedDate'), (N'UsersToDepartments', N'CreatedDate'), (N'UsersToDepartments', N'UpdatedDate');

DECLARE @Keep TABLE (TableName SYSNAME COLLATE DATABASE_DEFAULT, ColumnName SYSNAME COLLATE DATABASE_DEFAULT, Reason NVARCHAR(100), PRIMARY KEY (TableName, ColumnName));
INSERT @Keep (TableName, ColumnName, Reason)
VALUES /* already UTC */
       /* MBA-502: written in UTC from the start; converting them would shift them by 2-3 hours */
       (N'CalibrationCycleSpecialCalculations', N'CalibrationCycleStartDate', N'UTC'),
       (N'CalibrationCycleSpecialCalculations', N'CreatedDate', N'UTC'),
       (N'CalibrationCycleSpecialCalculations', N'RangeEnd', N'UTC'),
       (N'CalibrationCycleSpecialCalculations', N'RangeStart', N'UTC'),
       (N'CalibrationCycleSpecialCalculations', N'UpdatedDate', N'UTC'),
       (N'CalibrationManualReadings', N'ChangedUtc', N'UTC'), (N'CalibrationManualReadings', N'CreatedUtc', N'UTC'),
       (N'CalibrationManualReadings', N'ReadingTimeUtc', N'UTC'), (N'CalibrationManualReadings', N'UpdatedUtc', N'UTC'),
       (N'CalibrationReportFile', N'ArchiveModifiedAt', N'UTC'), (N'CalibrationReportFile', N'SyncedAt', N'UTC'),
       (N'CalibrationReportRevision', N'ClosedDate', N'UTC'), (N'CalibrationReportRevision', N'FirstSignedDate', N'UTC'),
       (N'CalibrationReportRevision', N'IssuedDate', N'UTC'), (N'CalibrationReportRevision', N'OpenedDate', N'UTC'),
       (N'CalibrationReportSampleLinks', N'LastRelinkAttemptUtc', N'UTC'), (N'CalibrationReportSampleLinks', N'LinkedUtc', N'UTC'),
       (N'CalibrationReportSampleLinks', N'RequestedUtc', N'UTC'), (N'CalibrationReportSampleLinks', N'WindowsFromUtc', N'UTC'),
       (N'CalibrationReportSampleLinks', N'WindowsToUtc', N'UTC'), (N'CalibrationReportSampleRanges', N'CreatedUtc', N'UTC'),
       (N'CalibrationReportSampleRanges', N'FromUtc', N'UTC'), (N'CalibrationReportSampleRanges', N'ToUtc', N'UTC'),
       (N'CalibrationReportSendLog', N'SentAt', N'UTC'), (N'CalibrationSamples', N'CreatedUtc', N'UTC'),
       (N'CalibrationSamples', N'ScanTimeUtc', N'UTC'), (N'CalibratorNotifications', N'ResolvedDate', N'UTC (IssueReportRevision)'),
       (N'CrmCatalogText', N'RefreshedAt', N'UTC'), (N'CrmDeviceDescription', N'RefreshedAt', N'UTC'),
       (N'CrmCustomerAttachmentConversion', N'AttemptedAt', N'UTC'), (N'CrmCustomerAttachmentConversion', N'ConvertedAt', N'UTC'),
       (N'CrmCustomerAttachments', N'AttachedAt', N'UTC (MBA-804, from Priority via fnPriorityMinutesToUtc)'),
       (N'CrmCustomerAttachments', N'FetchedAt', N'UTC'), (N'CrmCustomerInstructions', N'FetchedAt', N'UTC'),
       (N'CrmDeviceText', N'RefreshedAt', N'UTC'), (N'CrmOrderAttachmentConversion', N'AttemptedAt', N'UTC'),
       (N'CrmOrderAttachmentConversion', N'ConvertedAt', N'UTC'), (N'CrmOrderAttachments', N'FetchedAt', N'UTC'),
       (N'CrmOrderInstructions', N'RefreshedAt', N'UTC'), (N'CrmPartInfo', N'RefreshedAt', N'UTC'),
       (N'CustomerDevices', N'RefreshedAt', N'UTC'), (N'CustomerInvoiceDocument', N'AttemptedAt', N'UTC'),
       (N'CustomerInvoiceDocument', N'UploadedAt', N'UTC'), (N'CustomerPortalOtp', N'ConsumedAt', N'UTC'),
       (N'CustomerPortalOtp', N'CreatedAt', N'UTC'), (N'CustomerPortalOtp', N'ExpiresAt', N'UTC'),
       (N'CustomerPortalOtp', N'InvalidatedAt', N'UTC'), (N'CustomerPortalRequest', N'CreatedDate', N'UTC'),
       (N'CustomerPortalRequest', N'DecidedDate', N'UTC'), (N'CustomerPortalRequest', N'ResolvedDate', N'UTC'),
       (N'CustomerPortalRequestEvent', N'CreatedDate', N'UTC'), (N'CustomerPortalRevocation', N'RevokedAt', N'UTC'),
       (N'LoggerLastStation', N'CreateDate', N'UTC'), (N'LoggerLastStation', N'UpdatedDate', N'UTC'),
       (N'LoggerOwnershipTransfer', N'DismissedDate', N'UTC'), (N'LoggerOwnershipTransfer', N'TransferredDate', N'UTC'),
       (N'LoggerStationComPort', N'CreateDate', N'UTC'), (N'LoggerStationComPort', N'UpdatedDate', N'UTC'),
       (N'MeasurementDevicesHumidityCorrections', N'CreatedDate', N'UTC'), (N'OrderApprovalRequest', N'CreatedAt', N'UTC'),
       (N'OrderApprovalRequest', N'ExpiresAt', N'UTC'), (N'OrderApprovalRequest', N'InvalidatedAt', N'UTC'),
       (N'OrderApprovalRequest', N'PriorityCompletedAt', N'UTC'), (N'OrderApprovalRequest', N'RespondedAt', N'UTC'),
       (N'OrderDetailsCategoryBackup', N'CapturedAt', N'UTC'), (N'OrderNote', N'CreatedDate', N'UTC'),
       (N'OrderNote', N'DeletedDate', N'UTC'), (N'PartFamilyCategoryMap', N'UpdatedAt', N'UTC'),
       (N'PriorityCalibrationStatusCodes', N'UpdatedAt', N'UTC'), (N'PriorityCalibrationStatusFetch', N'LastWholeFetchAt', N'UTC'),
       (N'PriorityCalibrationStatusLog', N'FetchedAt', N'UTC'), (N'PriorityCancelledServiceCalls', N'FirstSeenAt', N'UTC'),
       (N'PriorityLinkedServer', N'UpdatedAt', N'UTC'), (N'PriorityStatusOutbox', N'AnsweredAt', N'UTC'),
       (N'PriorityStatusOutbox', N'RecordedAt', N'UTC'), (N'PriorityStatusOutbox', N'SentAt', N'UTC'),
       (N'PriorityStatusWriteMode', N'UpdatedAt', N'UTC'), (N'ReconcileCancelledServiceCallsLog', N'RanAt', N'UTC'),
       (N'StaffPasswordResets', N'ExpiresAt', N'UTC'), (N'StaffPasswordResets', N'RequestedAt', N'UTC'),
       (N'StaffPasswordResets', N'RevokedAt', N'UTC'), (N'StaffPasswordResets', N'UsedAt', N'UTC'),
       (N'StaffSignInFailures', N'FailedAt', N'UTC'),
       /* local on purpose */
       (N'CalibrationSamples', N'ScanTimeLocal', N'station wall clock, next to ScanTimeUtc'),
       (N'CalibrationManualReadings', N'ReadingTimeLocal', N'station wall clock, next to ReadingTimeUtc'),
       (N'MeasurementDevicesCorrections', N'CreatedDate', N'kyulan DateAdded: the SSIS watermark'),
       /* calendar days */
       (N'CalibrationReportRevision', N'BeforeActualCalibrationDate', N'day'), (N'CalibrationReportRevision', N'BeforeNextCalibrationDate', N'day'),
       (N'CalibratorsToWorkPlan', N'AssigmentDate', N'day'), (N'CarDowntimePeriodHistory', N'TreatmentEndDate', N'day'),
       (N'CarDowntimePeriodHistory', N'TreatmentStartDate', N'day'), (N'CarsToOrder', N'AssignDate', N'day'),
       (N'CustomerDevices', N'LastAdjustmentDate', N'day'), (N'CustomerDevices', N'NextCalibrationDate', N'day'),
       (N'MeasurementDeviceRanges', N'CalibrationDate', N'day'), (N'MeasurementDeviceRanges', N'NextCalibration', N'day'),
       (N'MeasurementDevices', N'CalibrationDate', N'day'), (N'MeasurementDevices', N'NextCalibration', N'day'),
       (N'OrderDetailsItems', N'ActualCalibrationDate', N'day'), (N'OrderDetailsItems', N'ActualReturnDate', N'day'),
       (N'OrderDetailsItems', N'CustomerReceivingDate', N'day'), (N'OrderDetailsItems', N'ExpectedReturnDate', N'day'),
       (N'OrderDetailsItems', N'NextCalibrationDate', N'day'), (N'OrderWorkPlans', N'WorkPlanOpenDate', N'day'),
       /* this script's own log */
       (N'TimeZoneConversionLog', N'ConvertedAt', N'this log');

/* the server's date/time columns in dbo (backup copies are kept as they were) */
DECLARE @Cols TABLE (TableName SYSNAME COLLATE DATABASE_DEFAULT, ColumnName SYSNAME COLLATE DATABASE_DEFAULT, TypeSql NVARCHAR(40), PRIMARY KEY (TableName, ColumnName));
INSERT @Cols (TableName, ColumnName, TypeSql)
SELECT t.name, c.name,
       CASE TYPE_NAME(c.user_type_id) WHEN 'datetime2' THEN CONCAT(N'DATETIME2(', c.scale, N')')
                                      ELSE UPPER(TYPE_NAME(c.user_type_id)) END
FROM sys.columns AS c
JOIN sys.tables  AS t ON t.object_id = c.object_id
WHERE t.schema_id = SCHEMA_ID(N'dbo')
  AND TYPE_NAME(c.user_type_id) IN ('datetime', 'datetime2', 'smalldatetime')
  AND t.name NOT LIKE N'%[_]Backup[_]%' AND t.name NOT LIKE N'%Backup[_]2%' AND t.name NOT LIKE N'Backup[_]%' AND t.name NOT LIKE N'zz[_]%';

IF EXISTS (SELECT 1 FROM @Cols AS x WHERE NOT EXISTS (SELECT 1 FROM @Convert AS v WHERE v.TableName = x.TableName AND v.ColumnName = x.ColumnName)
                                       AND NOT EXISTS (SELECT 1 FROM @Keep    AS k WHERE k.TableName = x.TableName AND k.ColumnName = x.ColumnName))
BEGIN
    SELECT Unclassified = x.TableName + N'.' + x.ColumnName, x.TypeSql
    FROM @Cols AS x
    WHERE NOT EXISTS (SELECT 1 FROM @Convert AS v WHERE v.TableName = x.TableName AND v.ColumnName = x.ColumnName)
      AND NOT EXISTS (SELECT 1 FROM @Keep    AS k WHERE k.TableName = x.TableName AND k.ColumnName = x.ColumnName);
    THROW 51000, 'A date/time column is in neither @Convert nor @Keep. Classify it first. Nothing was changed.', 1;
END;
IF EXISTS (SELECT 1 FROM @Convert AS v JOIN @Keep AS k ON k.TableName = v.TableName AND k.ColumnName = v.ColumnName)
    THROW 51001, 'A column is in both @Convert and @Keep. Nothing was changed.', 1;

/* columns already converted on this server (the log may not exist yet: read it only if it does) */
DROP TABLE IF EXISTS #Done;
CREATE TABLE #Done (TableName SYSNAME COLLATE DATABASE_DEFAULT, ColumnName SYSNAME COLLATE DATABASE_DEFAULT);
IF OBJECT_ID(N'dbo.TimeZoneConversionLog', N'U') IS NOT NULL
    EXEC (N'INSERT #Done (TableName, ColumnName) SELECT TableName, ColumnName FROM dbo.TimeZoneConversionLog;');

/* the plan: listed columns present here, not converted yet */
DECLARE @Plan TABLE (Seq INT IDENTITY, TableName SYSNAME COLLATE DATABASE_DEFAULT, ColumnName SYSNAME COLLATE DATABASE_DEFAULT, TypeSql NVARCHAR(40), NonNullRows INT NULL,
                     SampleBefore DATETIME2(3) NULL, SampleAfter DATETIME2(3) NULL);
INSERT @Plan (TableName, ColumnName, TypeSql)
SELECT x.TableName, x.ColumnName, x.TypeSql
FROM @Cols AS x
JOIN @Convert AS v ON v.TableName = x.TableName AND v.ColumnName = x.ColumnName
WHERE NOT EXISTS (SELECT 1 FROM #Done AS l WHERE l.TableName = x.TableName AND l.ColumnName = x.ColumnName)
ORDER BY x.TableName, x.ColumnName;

DECLARE @i INT = 1, @n INT = (SELECT COUNT(*) FROM @Plan), @Sql NVARCHAR(MAX), @Rows INT, @Sample DATETIME2(3);
WHILE @i <= @n
BEGIN
    SELECT @Sql = N'SELECT @r = COUNT(' + QUOTENAME(ColumnName) + N'), @s = MAX(' + QUOTENAME(ColumnName) + N') FROM dbo.' + QUOTENAME(TableName) + N';'
    FROM @Plan WHERE Seq = @i;
    EXEC sys.sp_executesql @Sql, N'@r INT OUTPUT, @s DATETIME2(3) OUTPUT', @r = @Rows OUTPUT, @s = @Sample OUTPUT;
    UPDATE @Plan SET NonNullRows = @Rows, SampleBefore = @Sample,
                     SampleAfter = CASE WHEN @Sample < '19000102' OR @Sample >= '29991231' THEN @Sample
                                        ELSE CAST(SWITCHOFFSET(@Sample AT TIME ZONE 'Israel Standard Time', '+00:00') AS DATETIME2(3)) END
    WHERE Seq = @i;
    SET @i += 1;
END;

SELECT Mode = CASE WHEN @Apply = 1 THEN 'APPLY' ELSE 'DRY RUN' END,
       [Column] = TableName + N'.' + ColumnName, TypeSql, NonNullRows, LatestBefore = SampleBefore, LatestAfter = SampleAfter
FROM @Plan ORDER BY Seq;

SELECT ColumnsToConvert = COUNT(*), RowsToConvert = SUM(NonNullRows),
       AlreadyConverted = (SELECT COUNT(*) FROM #Done)
FROM @Plan;

IF @Apply = 1
BEGIN
    /* Foreign keys over a converted column (2026-12-29: markers, remarks and measurement points point at
       their cycle by (OrderDetailsItemId, CalibrationCycleStartDate)). The tables they join are converted
       as one group, in one transaction: the keys are switched off, every table of the group updated, and
       the keys switched back on WITH CHECK, which re-validates every row - a link that no longer matches
       fails the group and rolls it back. Each other table is a group of its own. */
    DECLARE @Fk TABLE (FkName SYSNAME COLLATE DATABASE_DEFAULT, ChildTable SYSNAME COLLATE DATABASE_DEFAULT,
                       ParentTable SYSNAME COLLATE DATABASE_DEFAULT);
    INSERT @Fk (FkName, ChildTable, ParentTable)
    SELECT DISTINCT fk.name, OBJECT_NAME(fk.parent_object_id), OBJECT_NAME(fk.referenced_object_id)
    FROM sys.foreign_keys AS fk
    JOIN sys.foreign_key_columns AS fkc ON fkc.constraint_object_id = fk.object_id
    WHERE fk.is_disabled = 0
      AND EXISTS (SELECT 1 FROM @Plan AS p
                  WHERE (p.TableName = OBJECT_NAME(fkc.parent_object_id)     AND p.ColumnName = COL_NAME(fkc.parent_object_id, fkc.parent_column_id))
                     OR (p.TableName = OBJECT_NAME(fkc.referenced_object_id) AND p.ColumnName = COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id)));

    /* group = the parent table of such a key (one level is all there is); else the table itself */
    DECLARE @Groups TABLE (TableName SYSNAME COLLATE DATABASE_DEFAULT PRIMARY KEY, GroupName SYSNAME COLLATE DATABASE_DEFAULT);
    INSERT @Groups (TableName, GroupName)
    SELECT DISTINCT p.TableName, COALESCE((SELECT MIN(f.ParentTable) FROM @Fk AS f WHERE f.ChildTable = p.TableName OR f.ParentTable = p.TableName), p.TableName)
    FROM @Plan AS p;

    DECLARE @GroupList TABLE (Seq INT IDENTITY, GroupName SYSNAME COLLATE DATABASE_DEFAULT);
    INSERT @GroupList (GroupName) SELECT DISTINCT GroupName FROM @Groups ORDER BY GroupName;

    DECLARE @g INT = 1, @gn INT = (SELECT COUNT(*) FROM @GroupList), @Group SYSNAME,
            @Off NVARCHAR(MAX), @On NVARCHAR(MAX), @Updates NVARCHAR(MAX), @Log NVARCHAR(MAX);
    WHILE @g <= @gn
    BEGIN
        SELECT @Group = GroupName FROM @GroupList WHERE Seq = @g;

        SELECT @Off = STRING_AGG(CAST(N'ALTER TABLE dbo.' + QUOTENAME(f.ChildTable) + N' NOCHECK CONSTRAINT ' + QUOTENAME(f.FkName) + N';' AS NVARCHAR(MAX)), N' '),
               @On  = STRING_AGG(CAST(N'ALTER TABLE dbo.' + QUOTENAME(f.ChildTable) + N' WITH CHECK CHECK CONSTRAINT ' + QUOTENAME(f.FkName) + N';' AS NVARCHAR(MAX)), N' ')
        FROM @Fk AS f WHERE f.ParentTable = @Group;

        /* every pending column of a table in one UPDATE, so no table is ever half converted */
        SELECT @Updates = STRING_AGG(CAST(u.Stmt AS NVARCHAR(MAX)), N' ')
        FROM (SELECT Stmt = N'UPDATE dbo.' + QUOTENAME(p.TableName) + N' SET '
                          + STRING_AGG(CAST(QUOTENAME(p.ColumnName) + N' = CASE WHEN ' + QUOTENAME(p.ColumnName) + N' < ''19000102'' OR '
                                            + QUOTENAME(p.ColumnName) + N' >= ''29991231'' THEN ' + QUOTENAME(p.ColumnName)
                                            + N' ELSE CAST(SWITCHOFFSET(' + QUOTENAME(p.ColumnName)
                                            + N' AT TIME ZONE ''Israel Standard Time'', ''+00:00'') AS ' + p.TypeSql + N') END' AS NVARCHAR(MAX)), N', ')
                          + N';'
              FROM @Plan AS p JOIN @Groups AS gr ON gr.TableName = p.TableName
              WHERE gr.GroupName = @Group
              GROUP BY p.TableName) AS u;

        SELECT @Log = STRING_AGG(CAST(N'(N''' + p.TableName + N''', N''' + p.ColumnName + N''', ' + CAST(p.NonNullRows AS NVARCHAR(12)) + N')' AS NVARCHAR(MAX)), N', ')
        FROM @Plan AS p JOIN @Groups AS gr ON gr.TableName = p.TableName
        WHERE gr.GroupName = @Group;

        SET @Sql = N'SET XACT_ABORT ON; BEGIN TRANSACTION; '
                 + ISNULL(@Off, N'')
                 + CASE WHEN EXISTS (SELECT 1 FROM @Groups WHERE GroupName = @Group AND TableName = N'CustomerDevices')
                        THEN N' EXEC sys.sp_set_session_context @key = N''CustomerDevices.Writer'', @value = N''PriorityRefresh''; ' ELSE N' ' END
                 + @Updates
                 + CASE WHEN EXISTS (SELECT 1 FROM @Groups WHERE GroupName = @Group AND TableName = N'CustomerDevices')
                        THEN N' EXEC sys.sp_set_session_context @key = N''CustomerDevices.Writer'', @value = NULL; ' ELSE N' ' END
                 + ISNULL(@On, N'')
                 + N' INSERT dbo.TimeZoneConversionLog (TableName, ColumnName, RowsConverted) VALUES ' + @Log + N';'
                 + N' COMMIT;';
        EXEC sys.sp_executesql @Sql;
        SET @g += 1;
    END;

    SELECT Result = 'APPLIED', GroupsConverted = @gn, ColumnsConverted = @n,
           KeysRechecked = (SELECT COUNT(*) FROM @Fk);
END;
GO
