/*
    Set-NetworkLoggerConnection                                                         MBA-1071
    ---------------------------------------------------------------------------------------------
    Sets dbo.MeasurementDevices.Connection = 'IP' on the 16 network master loggers, so the app's
    logger setup keeps their network address instead of replacing it with COM1.

    WHY (read on PROD 2026-12-14):

    After Set-NetworkLoggerIPs.sql every network logger on MABA's list (16 of 18; 21-527 and
    21-596 have no record) carries its 10.3.3.x:3490 address in IP. Their Connection is either
    empty or 'USB + LAN' (the value imported from MABA 2000). The app's logger dialog only knows
    'COM' and 'IP'; anything else opens as COM, the address is not a COM port, so the field falls
    back to COM1, and saving writes Connection = 'COM', IP = 'COM1' through
    dbo.AssignMeasurmentDevicesToCalibrator. With Connection = 'IP' the dialog opens on IP with the
    address filled in, and a save keeps it.

    The station is not affected: CalibratorLoggerSettingsFromDb only acts on loggers whose saved
    details are a COM port.

    THE RULE, per listed MabaID, among ACTIVE rows (IsDeleted = 0) only:
      SET       exactly one active row, IP = the listed address, Connection not 'IP' -> Connection := 'IP'
      OK        exactly one active row, IP = the listed address, Connection = 'IP'   -> nothing
      REFUSED   no active row; more than one active row; or IP is not the listed address
                (someone changed it - look before touching it).
    A refused row is never written. Only Connection and UpdateDate change.
    Rows are addressed by MabaID, never by ID: the IDs differ between STAGE and PROD.

    Idempotent: a second run reports every row as OK and writes nothing.

    Run with @Apply = 0 first and read the plan. @Apply = 1 writes the SET rows and returns the
    same plan with ConnectionNow read back from the table.

    UNDO (all rows of one run share its UpdateDate, printed as RunStamp; the previous value of
    each row is in the plan as ConnectionBefore):
        UPDATE dbo.MeasurementDevices SET Connection = <ConnectionBefore>
        WHERE ID = <ID> AND UpdateDate = '<RunStamp>';
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DROP TABLE IF EXISTS #Plan;

DECLARE @Apply BIT = 0;

DECLARE @List TABLE
(
    MabaID NVARCHAR(100) COLLATE DATABASE_DEFAULT PRIMARY KEY,
    IP     NVARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL UNIQUE
);
INSERT @List (MabaID, IP) VALUES
    (N'21-431', N'10.3.3.46:3490'),   -- Fluke Hydra III 2638A
    (N'21-473', N'10.3.3.47:3490'),   -- Fluke Hydra III 2638A
    (N'21-474', N'10.3.3.34:3490'),
    (N'21-534', N'10.3.3.32:3490'),
    (N'21-549', N'10.3.3.38:3490'),   -- Fluke 2638A
    (N'21-597', N'10.3.3.35:3490'),
    (N'21-649', N'10.3.3.39:3490'),   -- Fluke 2638A
    (N'21-651', N'10.3.3.48:3490'),
    (N'31-80',  N'10.3.3.42:3490'),   -- GW Instek DAQ-9600
    (N'31-81',  N'10.3.3.40:3490'),   -- GW Instek DAQ-9600
    (N'31-83',  N'10.3.3.43:3490'),   -- GW Instek DAQ-9600
    (N'31-95',  N'10.3.3.51:3490'),   -- GW Instek DAQ-9600
    (N'31-96',  N'10.3.3.52:3490'),   -- GW Instek DAQ-9600
    (N'31-99',  N'10.3.3.55:3490'),   -- GW Instek DAQ-9600
    (N'31-100', N'10.3.3.54:3490'),   -- GW Instek DAQ-9600
    (N'80-1',   N'10.3.3.44:3490');   -- GW Instek DAQ-9600

DECLARE @RunStamp DATETIME2(0) = SYSDATETIME();

CREATE TABLE #Plan
(
    MabaID           NVARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
    ID               INT           NULL,
    Model            NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    IP               NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    ConnectionBefore NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    ConnectionAfter  NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    UpdateDateBefore DATETIME2     NULL,
    Action           VARCHAR(10)   NOT NULL,
    Reason           NVARCHAR(400) COLLATE DATABASE_DEFAULT NOT NULL
);

INSERT #Plan (MabaID, ID, Model, IP, ConnectionBefore, ConnectionAfter, UpdateDateBefore, Action, Reason)
SELECT l.MabaID, md.ID, md.Model, md.IP, md.Connection, N'IP', md.UpdateDate,
       CASE
           WHEN md.ID IS NULL                                  THEN 'REFUSED'
           WHEN COUNT(md.ID) OVER (PARTITION BY l.MabaID) > 1  THEN 'REFUSED'
           WHEN ISNULL(LTRIM(RTRIM(md.IP)), N'') <> l.IP       THEN 'REFUSED'
           WHEN LTRIM(RTRIM(md.Connection)) = N'IP'            THEN 'OK'
           ELSE 'SET'
       END,
       CASE
           WHEN md.ID IS NULL                                  THEN N'no active row with this MabaID'
           WHEN COUNT(md.ID) OVER (PARTITION BY l.MabaID) > 1  THEN N'more than one active row with this MabaID'
           WHEN ISNULL(LTRIM(RTRIM(md.IP)), N'') <> l.IP       THEN CONCAT(N'IP is not the listed address ', l.IP)
           WHEN LTRIM(RTRIM(md.Connection)) = N'IP'            THEN N'already IP'
           ELSE N'Connection is not IP'
       END
FROM @List AS l
LEFT JOIN dbo.MeasurementDevices AS md
       ON md.MabaID = l.MabaID AND md.IsDeleted = 0;

/* a non-SET row keeps its Connection */
UPDATE #Plan SET ConnectionAfter = ConnectionBefore WHERE Action <> 'SET';

IF @Apply = 1
BEGIN
    BEGIN TRAN;

    UPDATE md
    SET    md.Connection = N'IP',
           md.UpdateDate = @RunStamp
    FROM   dbo.MeasurementDevices AS md
    JOIN   #Plan AS p ON p.ID = md.ID AND p.Action = 'SET'
    WHERE  md.IsDeleted = 0
      AND  LTRIM(RTRIM(md.IP)) = p.IP                          -- re-checked at write time
      AND  ISNULL(LTRIM(RTRIM(md.Connection)), N'') <> N'IP';

    IF @@ROWCOUNT <> (SELECT COUNT(*) FROM #Plan WHERE Action = 'SET')
    BEGIN
        ROLLBACK;
        THROW 51000, 'Row count changed between plan and write - nothing was applied. Re-run the dry run.', 1;
    END

    COMMIT;
END

SELECT DB_NAME()                             AS DatabaseName,
       IIF(@Apply = 1, 'APPLIED', 'DRY RUN') AS Mode,
       @RunStamp                             AS RunStamp,
       p.MabaID, p.ID, p.Model, p.IP,
       p.ConnectionBefore, p.ConnectionAfter,
       md.Connection                         AS ConnectionNow,
       p.UpdateDateBefore,
       p.Action, p.Reason
FROM #Plan AS p
LEFT JOIN dbo.MeasurementDevices AS md ON md.ID = p.ID
ORDER BY CASE p.Action WHEN 'REFUSED' THEN 0 WHEN 'SET' THEN 1 ELSE 2 END, p.MabaID, p.ID;
