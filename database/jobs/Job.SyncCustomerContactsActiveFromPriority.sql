/*
    SQL Agent job: MABA - Sync contact active flag from Priority                       MBA-1085
    ---------------------------------------------------------------------------------------------
    Runs stg.SyncCustomerContactsActiveFromPriority every 5 minutes.

    That procedure copies Priority's PHONEBOOK.INACTIVE onto dbo.CustomerContacts.IsActive and
    revokes the portal sessions of any address left with no active contact. It is what makes a
    contact deactivated in Priority lose the customer portal within minutes. Without this job the
    flag only moves when someone runs the procedure by hand - which is how PROD ended up with 0
    inactive contacts while Priority had 9,183 (2026-12-20).

    BEFORE CREATING THE JOB ON A SERVER
    -----------------------------------
    The job applies with the procedure's defaults: @MaxChanges = 500 IsActive changes and
    (MBA-1115) @MaxFlagChanges = 500 IsPrimary / DoNotMail changes, each guarded on its own.
    A kind over its limit is refused and the other kind is still written; the run then fails
    with 51086 (IsActive refused) or 51087 (flags refused). Only when both are refused is
    nothing written.

    Before the first run on a database:
      1. MBA-1115: repair the flags with database/data/Reload-CustomerContactsPrimaryDoNotMail.sql
         (dry run, @Apply = 1, dry run again = 0), so the flag backlog (~2,500 rows) does not
         trip @MaxFlagChanges.
      2. Catch up the IsActive backlog - about 9,000 rows on PROD - by hand:

        EXEC stg.SyncCustomerContactsActiveFromPriority;                                -- read it
        EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1, @MaxChanges = NULL; -- once

    and only then create the job. A later failure with 51086 or 51087 means a mass change
    arrived from Priority; read the dry run before doing anything.

    HOW TO RUN THIS
    ---------------
    1. SSMS, connect to 51.17.121.203 (the QCC instance) as sysadmin or with SQLAgentUserRole in
       msdb (database/jobs/Grant-SqlAgentJobRights.sql). app_stage / app_prod cannot create jobs.
    2. SQL Server Agent must be running (Object Explorer, bottom node).
    3. Set @Database below, open this file and Execute. It targets msdb.
    4. Verify: Jobs > the job > Start Job at Step. It should take a few seconds.

    Safe to re-run: it drops the job first if it already exists.

    STAGE and PROD share one SQL Server, and job names are unique per server. The bare name is
    PROD's; any other database gets its name as a suffix and starts 2.5 minutes later, so the two
    never read Priority at the same moment. STAGE's job reads priority-test (dbo.PriorityLinkedServer).
*/

USE msdb;
GO

DECLARE @JobName   SYSNAME = N'MABA - Sync contact active flag from Priority',
        @Database  SYSNAME = N'Calibrator',   /* CalibratorProd when promoting */
        @StartTime INT     = 0,               /* 00:00:00, HHMMSS; then every 5 minutes */
        @JobId     UNIQUEIDENTIFIER;

IF @Database <> N'CalibratorProd'
    SELECT @JobName += N' (' + @Database + N')', @StartTime = 230;   /* 00:02:30 */

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @JobName)
    EXEC msdb.dbo.sp_delete_job @job_name = @JobName, @delete_unused_schedule = 1;

EXEC msdb.dbo.sp_add_job
     @job_name    = @JobName,
     @enabled     = 1,
     @description = N'MBA-1085. Copies Priority PHONEBOOK.INACTIVE onto CustomerContacts.IsActive and revokes the portal sessions of contacts left with no active row. MBA-1115: also copies ORDFLAG onto IsPrimary and MBA_NOTMAIL onto DoNotMail. Read-only against Priority.',
     @owner_login_name = N'sa',
     @job_id      = @JobId OUTPUT;

EXEC msdb.dbo.sp_add_jobstep
     @job_id            = @JobId,
     @step_name         = N'Sync contact active flag',
     @subsystem         = N'TSQL',
     @database_name     = @Database,
     @command           = N'EXEC stg.SyncCustomerContactsActiveFromPriority @Apply = 1;',
     /* No retries: the next run is 5 minutes away anyway, and a retry of a 51086 / 51087
        refusal would only fail again. */
     @retry_attempts    = 0,
     @on_success_action = 1,   /* quit reporting success */
     @on_fail_action    = 2;   /* quit reporting failure, so a broken link or 51086 / 51087 is visible */

EXEC msdb.dbo.sp_add_jobschedule
     @job_id               = @JobId,
     @name                 = @JobName,
     @freq_type            = 4,   /* daily */
     @freq_interval        = 1,
     @freq_subday_type     = 4,   /* minutes */
     @freq_subday_interval = 5,
     @active_start_time    = @StartTime;

EXEC msdb.dbo.sp_add_jobserver
     @job_id      = @JobId,
     @server_name = N'(LOCAL)';

PRINT 'Job created: ' + @JobName;
GO

/*
    Check it afterwards
    -------------------
        SELECT TOP (20) j.name, h.run_date, h.run_time, h.run_duration,
               outcome = CASE h.run_status WHEN 0 THEN 'failed' WHEN 1 THEN 'succeeded'
                                           WHEN 3 THEN 'cancelled' ELSE 'other' END,
               h.message
        FROM msdb.dbo.sysjobs AS j
        JOIN msdb.dbo.sysjobhistory AS h ON h.job_id = j.job_id
        WHERE j.name LIKE N'MABA - Sync contact active flag from Priority%'
          AND h.step_id = 0
        ORDER BY h.run_date DESC, h.run_time DESC;

    And that the flag follows Priority (expect 0 after a run):
        EXEC stg.SyncCustomerContactsActiveFromPriority;   -- WouldDeactivate / WouldReactivate
*/
