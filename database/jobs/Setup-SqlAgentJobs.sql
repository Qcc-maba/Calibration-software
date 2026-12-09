/*
    SQL Agent jobs for the MABA calibration database
    ---------------------------------------------------------------------------------------------
    Creates the Priority refresh jobs in one place, and REFUSES TO RUN with a readable explanation
    if the connected login cannot create them - rather than failing on statement 40 with
    "EXECUTE permission was denied on the object 'sp_add_job'".

        MABA - Refresh packing data from Priority     02:00   dbo.RefreshPackingDataFromPriority
        MABA - Refresh device descriptions            02:30   dbo.RefreshDeviceDescriptions
        MABA - Refresh Priority calibration status    hourly at :20
                                                              dbo.RefreshPriorityCalibrationStatus (MBA-911)
        MABA - Refresh customer devices               hourly at :40
        MABA - Refresh customer devices (full)        03:00   dbo.RefreshCustomerDevicesFromPriority (MBA-996)
        MABA - Send calibration status to Priority    every 5 minutes from 00:01
                                                              dbo.SendPriorityStatusOutbox (MBA-911)

    Set @Database below. Everything else has a working default.

    STAGE AND PROD SHARE ONE SQL SERVER, and SQL Agent job names are unique per server. So every job
    name carries the environment: the names above are PROD's, and any other database gets its name
    as a suffix, e.g. "MABA - Refresh device descriptions (Calibrator)". Each run deletes and recreates
    only the jobs of its own @Database, so a STAGE run can never replace or repoint PROD's jobs.
    Job.RefreshPackingDataFromPriority.sql follows the same naming.

    A non-PROD run also starts 15 minutes later than PROD, so the two environments do not pull across
    the same linked server into Priority at the same moment.

    Set @OwnerLogin = N'sa' when a sysadmin runs this. Left NULL, the jobs are owned by that person's
    login, and they start failing when the login is disabled or removed.

    WHO CAN RUN THIS
    ----------------
    A login that is sysadmin, or one in msdb's SQLAgentUserRole. app_prod is NEITHER by default -
    it is db_owner in CalibratorProd and has no principal in msdb at all. If that is the account
    you are connected as, the preflight below will say so and stop; run Grant-SqlAgentJobRights.sql
    as a sysadmin first, or connect as one and set @OwnerLogin = N'sa'.

    SQL Server Agent must also be running. The preflight checks that too, because a job on a
    stopped Agent never fires and never complains.

    Safe to re-run: each job is dropped first if it exists.

    WHAT THE TWO JOBS DO
    --------------------
    Refresh packing data - follows OrderDetailsItems.DOC_N to the Priority goods-receipt document
    (TYPE 'N') and brings back two fields the sync never carried: whether the device arrived in the
    customer's own packaging (MBA_CUSTPACK) and the date we booked it in. Without a schedule both
    freeze at whatever the last manual run produced. On STAGE the first run read 4,414 receipts,
    dated 3,604 items and flagged 82 order lines as customer-packed.

    Refresh device descriptions - rebuilds dbo.CrmDeviceDescription from MBA_DOCLOAD.SERNDES,
    un-reversing Priority's visual-order text on the way in (MBA-666). 3,000 descriptions on STAGE.
    On PROD the table is currently EMPTY - this job is what fills it, and dbo.GetCalibrationItems
    returns nothing until it has run at least once.

    Refresh Priority calibration status - mirrors Priority's calibration status log
    (MBA_CALIBSTATSLOG: received, calibration opened, report generated, signatures, packed, sent)
    into dbo.PriorityCalibrationStatusLog for the Docs we hold (MBA-911). Hourly, because this is
    progress people watch during the day; an incremental run is one or two linked-server
    round-trips. The first scheduled run does the backfill of every Doc's whole log, which needs no
    preparation: on STAGE (2026-11-11) it took 6 seconds for 5,876 Docs and 12 round-trips. A PROD
    deploy still does that first run by hand, to check the result: see the notes at the end of
    dbo.RefreshPriorityCalibrationStatus.sql.

    Refresh customer devices - keeps dbo.CustomerDevices in step with Priority's device register
    (MBA-996): hourly for the devices Priority changed, and a full pass at 03:00 because
    MBA_SERNUMBERS (model, manufacturer, interval) has no UDATE. Run
    dbo.RefreshCustomerDevicesFromPriority @Apply = 0, then @Apply = 1, once by hand, then enable the two
    jobs: this script creates them DISABLED, so they cannot do that first load unattended. The first
    run loads the whole register (about 590k devices, 1.5 minutes on STAGE).

    Send calibration status to Priority - the only job that WRITES to Priority (MBA-911 phase 3).
    It writes the calibration steps the app recorded into Priority's load table, and collects
    Priority's answer for the ones already written. It sends only while
    dbo.PriorityStatusWriteMode is 'Send'; in any other mode it just collects answers, which is a
    no-op until something has been sent. So it is created ENABLED: switching sending on and off is
    the mode row's job, not the Agent's. Every 5 minutes, like the lab's own UpdateDocPriority and
    to_priority_MBA_CALIBLOAD jobs on the Priority server.

    Every other job only READS from Priority.

    02:00 and 02:30 were chosen so the two nightly pulls do not overlap each other or the working
    day. :20 past the hour keeps the status refresh clear of the hourly order load. Those are PROD's
    times; see the 15-minute offset above for any other database.
*/

/*  NOTE: no USE msdb anywhere in this file, deliberately. A login with no principal in msdb - which
    is exactly the case this script exists to diagnose - cannot even switch to it, so USE would fail
    before the preflight had a chance to explain why. Every Agent object is addressed as
    msdb.dbo.<name> instead, which needs no context switch. The whole file is one batch, so RETURN
    below genuinely stops it.  */

SET NOCOUNT ON;

DECLARE @Database    SYSNAME = N'CalibratorProd',   /* N'Calibrator' for STAGE */
        @OwnerLogin  SYSNAME = NULL,                /* NULL = whoever is running this. N'sa' also fine */
        @PackingTime INT     = 20000,               /* 02:00:00, HHMMSS */
        @DescribeTime INT    = 23000,               /* 02:30:00 */
        @StatusTime  INT     = 2000,                /* 00:20:00, then every hour */
        @DevicesTime INT     = 4000,                /* 00:40:00, then every hour (MBA-996) */
        @DevicesFullTime INT = 30000,               /* 03:00:00 (MBA-996) */
        @SendTime    INT     = 100;                 /* 00:01:00, then every 5 minutes (MBA-911) */

SET @OwnerLogin = COALESCE(@OwnerLogin, SUSER_SNAME());

/* PROD keeps the original names; see "STAGE AND PROD SHARE ONE SQL SERVER" above. */
DECLARE @NameSuffix SYSNAME =
    CASE WHEN @Database = N'CalibratorProd' THEN N'' ELSE N' (' + @Database + N')' END;

/* HHMMSS arithmetic: fine for the defaults above, none of which is past :44 of its hour. */
IF @NameSuffix <> N''
    SELECT @PackingTime += 1500, @DescribeTime += 1500, @StatusTime += 1500,
           @DevicesTime += 1500, @DevicesFullTime += 1500,
           /* 15 minutes is a multiple of the sender's 5, so it would fire on PROD's minutes:
              2 more puts it at 00:18, :23, ... against PROD's 00:01, :06, ... */
           @SendTime += 1700;

/* ============================================================================================= */
/*  Preflight - say why this will not work BEFORE writing anything                                */
/* ============================================================================================= */
DECLARE @Problems TABLE (Seq INT IDENTITY, Problem NVARCHAR(400));
DECLARE @Sysadmin BIT = IS_SRVROLEMEMBER('sysadmin'),
        @CanReadJobs BIT = 0;

/*  Probe what the script actually needs rather than something that correlates with it.

    Two indirect tests were tried first and both said yes when the answer was no. IS_ROLEMEMBER
    answers for the CURRENT database, not msdb. And HAS_DBACCESS('msdb') returns 1 for app_prod -
    guest gets it into the database - while SELECT on dbo.sysjobs is still denied, so the preflight
    passed and the script then died on the first real statement. Reading sysjobs is the smallest
    thing this script cannot do without, so read sysjobs.  */
BEGIN TRY
    DECLARE @Probe INT = (SELECT TOP (1) 1 FROM msdb.dbo.sysjobs);
    SET @CanReadJobs = 1;
END TRY
BEGIN CATCH
    SET @CanReadJobs = 0;
END CATCH

IF @Sysadmin <> 1 AND @CanReadJobs = 0
    INSERT @Problems (Problem) VALUES
      (N'This login cannot read msdb.dbo.sysjobs, so it cannot create, see or start a job. '
     + N'Run database/jobs/Grant-SqlAgentJobRights.sql as a sysadmin, or reconnect as one.');

/*  A SQLAgentUserRole member may only create jobs it owns. Asking for another login as the owner
    fails with a message that does not say that, so catch it here.  */
IF @Sysadmin <> 1 AND @OwnerLogin <> SUSER_SNAME()
    INSERT @Problems (Problem) VALUES
      (N'@OwnerLogin names another login. Only a sysadmin can create a job owned by someone else - '
     + N'leave @OwnerLogin NULL so the job is owned by whoever runs this.');

/*  Whether the Agent is running is worth knowing but must never break the preflight. On SQL Server
    2022 sys.dm_server_services needs VIEW SERVER PERFORMANCE STATE, which is NOT the same as
    VIEW SERVER STATE - app_prod holds the second and not the first, so guarding on the obvious
    permission still let the DMV raise. TRY/CATCH is the only version of this that cannot be wrong
    about which permission the DMV happens to want.  */
DECLARE @AgentState SYSNAME = N'unknown - this login cannot read the service list';
BEGIN TRY
    SELECT TOP (1) @AgentState = status_desc
    FROM sys.dm_server_services WHERE servicename LIKE N'%Agent%';
END TRY
BEGIN CATCH
    SET @AgentState = N'unknown - this login cannot read the service list';
END CATCH

IF @AgentState NOT IN (N'Running', N'unknown - this login cannot read the service list')
    INSERT @Problems (Problem) VALUES
      (N'SQL Server Agent is ' + @AgentState + N'. The jobs would be created and would never fire. '
     + N'Object Explorer > SQL Server Agent > right-click > Start.');

IF DB_ID(@Database) IS NULL
    INSERT @Problems (Problem) VALUES (N'@Database ' + @Database + N' does not exist on this server.');

/*  The default target is PROD, and a procedure can exist on one environment only. A job for a missing
    procedure is created without complaint and then fails on every run, so refuse before anything is
    deleted. This also catches a login that cannot see @Database at all: OBJECT_ID is NULL for it too.  */
IF DB_ID(@Database) IS NOT NULL
    INSERT @Problems (Problem)
    SELECT N'dbo.' + p.Name + N' was not found in ' + @Database + N', or this login cannot see it. '
         + N'Its job would fail on every run: deploy the procedure, or set @Database to the right database.'
    FROM (VALUES (N'RefreshPackingDataFromPriority'),
                 (N'RefreshDeviceDescriptions'),
                 (N'RefreshPriorityCalibrationStatus'),
                 (N'RefreshCustomerDevicesFromPriority'),
                 (N'SendPriorityStatusOutbox')) AS p (Name)
    WHERE OBJECT_ID(QUOTENAME(@Database) + N'.dbo.' + p.Name, N'P') IS NULL;

/*  Job names with no suffix are PROD's. One that points anywhere else means PROD lost that job to an
    old run for STAGE, and creating the STAGE jobs beside it would hide that: STAGE would refresh twice
    and PROD not at all. A PROD run is exempt because it is the repair: it recreates those names against
    CalibratorProd. TRY/CATCH because a non-sysadmin may be denied sysjobsteps.  */
IF @NameSuffix <> N''
BEGIN TRY
    INSERT @Problems (Problem)
    SELECT N'Job "' + j.name + N'" has no environment in its name, so it should be PROD''s, but it runs in '
         + s.database_name + N'. Repair it first: point that job''s step at CalibratorProd, or run this script for CalibratorProd once all its procedures are deployed there.'
    FROM msdb.dbo.sysjobs AS j
    JOIN msdb.dbo.sysjobsteps AS s ON s.job_id = j.job_id
    WHERE j.name LIKE N'MABA - %' AND j.name NOT LIKE N'% (%)'
      AND s.database_name <> N'CalibratorProd';
END TRY
BEGIN CATCH
    PRINT 'note: could not read the existing job steps, so old jobs pointing at the wrong database were not checked.';
END CATCH

IF EXISTS (SELECT 1 FROM @Problems)
BEGIN
    SELECT Refusing_to_run = Problem FROM @Problems ORDER BY Seq;
    SELECT Connected_as   = SUSER_SNAME(),
           IsSysadmin     = @Sysadmin,
           CanReadJobs    = @CanReadJobs,
           AgentService   = @AgentState,
           TargetDatabase = @Database;
    RETURN;
END

/*  Past the preflight but not sysadmin: msdb is reachable, though whether this login is in
    SQLAgentUserRole cannot be read from here. If sp_add_job comes back with "EXECUTE permission
    was denied", that is the missing role and Grant-SqlAgentJobRights.sql adds it.  */
IF @Sysadmin <> 1
    PRINT 'note: not sysadmin. If the next statement is denied, the SQLAgentUserRole membership is missing.';

/* ============================================================================================= */
/*  The jobs                                                                                      */
/* ============================================================================================= */
DECLARE @JobId UNIQUEIDENTIFIER, @Name SYSNAME;

/* ---- 1. packing data -------------------------------------------------------------------------- */
SET @Name = N'MABA - Refresh packing data from Priority' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

/*  @JobId MUST be NULL going in. sp_add_job validates that, and the failure is not obvious:
    the second job's sp_add_job is rejected, @JobId keeps pointing at the FIRST job, and its
    sp_add_jobstep / sp_add_jobschedule then attach to that job instead. Because the first job
    has already been posted to a target server by then, the error that surfaces is
    "Cannot add, update, or delete a job that originated from an MSX server" - which sends you
    looking at server names and MSX enlistment, neither of which is the problem. Seen on
    CalibratorProd, 01/09: one job left holding two steps and two schedules, the other absent. */
SET @JobId = NULL;

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 1,
     @description      = N'Reads the Priority goods-receipt document (TYPE N) through OrderDetailsItems.DOC_N and fills in customer-packing and lab-receiving date. Read-only against Priority.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.RefreshPackingDataFromPriority',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.RefreshPackingDataFromPriority;',
     @retry_attempts = 2,
     @retry_interval = 5,     /* minutes - the linked server is the usual reason for a retry */
     @on_success_action = 1,  /* quit reporting success */
     @on_fail_action    = 2;  /* quit reporting failure */

EXEC msdb.dbo.sp_add_jobschedule
     @job_id           = @JobId,
     @name             = N'Nightly 02:00',
     @freq_type        = 4,   /* daily */
     @freq_interval    = 1,
     @active_start_time = @PackingTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ---- 2. device descriptions ------------------------------------------------------------------- */
SET @Name = N'MABA - Refresh device descriptions' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

SET @JobId = NULL;   /* see the note on the first job */

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 1,
     @description      = N'Rebuilds dbo.CrmDeviceDescription from Priority MBA_DOCLOAD.SERNDES, un-reversing the visual-order text (MBA-666). Read-only against Priority.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.RefreshDeviceDescriptions',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.RefreshDeviceDescriptions;',
     @retry_attempts = 2,
     @retry_interval = 5,
     @on_success_action = 1,
     @on_fail_action    = 2;

EXEC msdb.dbo.sp_add_jobschedule
     @job_id           = @JobId,
     @name             = N'Nightly 02:30',
     @freq_type        = 4,
     @freq_interval    = 1,
     @active_start_time = @DescribeTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ---- 3. Priority calibration status (MBA-911) ------------------------------------------------- */
SET @Name = N'MABA - Refresh Priority calibration status' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

SET @JobId = NULL;   /* see the note on the first job */

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 1,
     @description      = N'Mirrors Priority MBA_CALIBSTATSLOG into dbo.PriorityCalibrationStatusLog for the Docs we hold (MBA-911). Read-only against Priority.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.RefreshPriorityCalibrationStatus @Apply = 1',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.RefreshPriorityCalibrationStatus @Apply = 1;',
     @retry_attempts = 2,
     @retry_interval = 5,
     @on_success_action = 1,
     @on_fail_action    = 2;

EXEC msdb.dbo.sp_add_jobschedule
     @job_id               = @JobId,
     @name                 = N'Hourly at :20',
     @freq_type            = 4,   /* daily ...                 */
     @freq_interval        = 1,
     @freq_subday_type     = 8,   /* ... repeating every N hours */
     @freq_subday_interval = 1,
     @active_start_time    = @StatusTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ---- 4. customer devices, hourly (MBA-996) ---------------------------------------------------- */
SET @Name = N'MABA - Refresh customer devices' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

SET @JobId = NULL;   /* see the note on the first job */

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 0,   /* enable after the first load by hand - see the header */
     @description      = N'Brings the devices Priority changed in the last hour (SERNUMBERS.UDATE) into dbo.CustomerDevices (MBA-996). Read-only against Priority.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.RefreshCustomerDevicesFromPriority @Apply = 1',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.RefreshCustomerDevicesFromPriority @Apply = 1;',
     @retry_attempts = 2,
     @retry_interval = 5,
     @on_success_action = 1,
     @on_fail_action    = 2;

EXEC msdb.dbo.sp_add_jobschedule
     @job_id               = @JobId,
     @name                 = N'Hourly at :40',
     @freq_type            = 4,
     @freq_interval        = 1,
     @freq_subday_type     = 8,
     @freq_subday_interval = 1,
     @active_start_time    = @DevicesTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ---- 5. customer devices, nightly full (MBA-996) ---------------------------------------------- */
SET @Name = N'MABA - Refresh customer devices (full)' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

SET @JobId = NULL;   /* see the note on the first job */

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 0,   /* enable after the first load by hand - see the header */
     @description      = N'Re-reads the whole Priority device register into dbo.CustomerDevices (MBA-996): MBA_SERNUMBERS has no UDATE, so model, manufacturer and interval edits only arrive this way. Read-only against Priority.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.RefreshCustomerDevicesFromPriority @Apply = 1, @FullRefresh = 1',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.RefreshCustomerDevicesFromPriority @Apply = 1, @FullRefresh = 1;',
     @retry_attempts = 2,
     @retry_interval = 5,
     @on_success_action = 1,
     @on_fail_action    = 2;

EXEC msdb.dbo.sp_add_jobschedule
     @job_id           = @JobId,
     @name             = N'Nightly 03:00',
     @freq_type        = 4,
     @freq_interval    = 1,
     @active_start_time = @DevicesFullTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ---- 6. send calibration status to Priority (MBA-911) ---------------------------------------- */
SET @Name = N'MABA - Send calibration status to Priority' + @NameSuffix;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
    EXEC msdb.dbo.sp_delete_job @job_name = @Name, @delete_unused_schedule = 1;

SET @JobId = NULL;   /* see the note on the first job */

EXEC msdb.dbo.sp_add_job
     @job_name         = @Name,
     @enabled          = 1,   /* the mode row decides whether anything is sent - see the header */
     @description      = N'Writes the calibration steps the app recorded (dbo.PriorityStatusOutbox) into Priority''s load table MBA_CALIBLOAD_INIT, and collects Priority''s answers (MBA-911). Sends only while dbo.PriorityStatusWriteMode is Send.',
     @owner_login_name = @OwnerLogin,
     @job_id           = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id         = @JobId,
     @step_name      = N'EXEC dbo.SendPriorityStatusOutbox @Apply = 1',
     @subsystem      = N'TSQL',
     @database_name  = @Database,
     @command        = N'EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;',
     @retry_attempts = 0,   /* the next run is 5 minutes away; a row that failed is retried then */
     @on_success_action = 1,
     @on_fail_action    = 2;

EXEC msdb.dbo.sp_add_jobschedule
     @job_id               = @JobId,
     @name                 = N'Every 5 minutes',
     @freq_type            = 4,   /* daily ...                   */
     @freq_interval        = 1,
     @freq_subday_type     = 4,   /* ... repeating every N minutes */
     @freq_subday_interval = 5,
     @active_start_time    = @SendTime;

EXEC msdb.dbo.sp_add_jobserver @job_id = @JobId, @server_name = N'(local)';
PRINT 'created: ' + @Name;

/* ============================================================================================= */
SELECT Job        = j.name,
       Enabled    = j.enabled,
       Owner      = SUSER_SNAME(j.owner_sid),
       Database_  = s.database_name,
       Command    = s.command,
       StartsAt   = STUFF(STUFF(RIGHT('000000' + CAST(sch.active_start_time AS VARCHAR(6)), 6), 5, 0, ':'), 3, 0, ':')
FROM msdb.dbo.sysjobs AS j
JOIN msdb.dbo.sysjobsteps AS s ON s.job_id = j.job_id
LEFT JOIN msdb.dbo.sysjobschedules AS js ON js.job_id = j.job_id
LEFT JOIN msdb.dbo.sysschedules AS sch ON sch.schedule_id = js.schedule_id
WHERE j.name LIKE N'MABA - %'
ORDER BY j.name;

PRINT '';
PRINT 'Now test each one without waiting for 02:00:';
PRINT '  SQL Server Agent > Jobs > right-click the job > Start Job at Step';
PRINT 'Packing finishes in under a minute. Device descriptions takes a little longer - it reads';
PRINT '3,000 descriptions across the linked server.';
PRINT '';
PRINT 'Afterwards, that they actually did something:';
PRINT '  SELECT COUNT(*) FROM ' + QUOTENAME(@Database) + '.dbo.CrmDeviceDescription;                  -- expect ~3,000';
PRINT '  SELECT COUNT(*) FROM ' + QUOTENAME(@Database) + '.dbo.OrderDetailsItems WHERE CustomerReceivingDate IS NOT NULL;';
PRINT '';
PRINT 'And that the Agent ran them:';
PRINT '  SELECT j.name, h.run_date, h.run_time, h.run_duration,';
PRINT '         CASE h.run_status WHEN 0 THEN ''failed'' WHEN 1 THEN ''succeeded'' ELSE ''other'' END,';
PRINT '         h.message';
PRINT '  FROM msdb.dbo.sysjobs j JOIN msdb.dbo.sysjobhistory h ON h.job_id = j.job_id';
PRINT '  WHERE j.name LIKE ''MABA - %'' AND h.step_id = 0 ORDER BY h.run_date DESC, h.run_time DESC;';
