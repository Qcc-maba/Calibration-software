/*
    Set-NetworkLoggerIPs                                                                MBA-1071
    ---------------------------------------------------------------------------------------------
    Fills dbo.MeasurementDevices.IP for the network master loggers whose record exists but has no
    address.

    WHY (measured read-only on 2026-12-03):

    MABA keeps a list of its 18 network master loggers (IP:port,MABA number, all 10.3.3.x:3490,
    the factory socket port of the GW Instek DAQ-9600 and the Fluke Hydra III 2638A). The list
    lives outside the repo. Compared with it, STAGE and PROD are identical:
      - 6 records already carry the listed IP (21-474, 21-534, 21-597, 21-651, 31-81, 31-83);
      - 10 records exist, one active row each, classed Data logger (MainClassId 7), with IP NULL:
        Hydra III 2638A 21-431, 21-473, 21-549, 21-649 and DAQ-9600 31-80, 31-95, 31-96, 31-99,
        31-100, 80-1. Those are the rows this script fills;
      - 21-527 and 21-596 have no record at all and are not handled here (no record is created).
    No listed address is held by any other device on either database.

    THE RULE, per listed MabaID, among ACTIVE rows (IsDeleted = 0) only:
      SET       exactly one active row, IP NULL or blank          -> IP := the listed address
      OK        exactly one active row, IP already the listed one -> nothing
      REFUSED   no active row; more than one active row; the row already holds a DIFFERENT IP
                (an address or a COM port - someone set it on purpose); or the listed address is
                already held by another active device.
    A refused row is never written. The other rows are, so a refusal is reported, not fatal.
    Only IP and UpdateDate change; Connection, UpdateUserID and everything else stay as they are.
    Rows are addressed by MabaID, never by ID: the IDs differ between STAGE and PROD
    (21-431 is 4002 on STAGE and 2178 on PROD).

    NOTE: dbo.AssignMeasurmentDevicesToCalibrator (the app's logger setup) overwrites IP and
    Connection with whatever the calibrator saves, NULL included. A logger saved there without an
    address loses the one set here; re-running this script puts it back.

    Idempotent: a second run reports every row as OK and writes nothing.

    Run it with @Apply = 0 first and read the plan: one row per listed MabaID (per active row when
    there are several) with IPBefore, IPAfter, Action and Reason. @Apply = 1 writes the SET rows
    and returns the same plan with IPNow read back from the table.

    UNDO (all rows of one run share its UpdateDate, printed as RunStamp in the plan):
        UPDATE dbo.MeasurementDevices SET IP = NULL
        WHERE ID IN (<the SET rows' IDs from the plan>) AND UpdateDate = '<RunStamp>';
    (the previous UpdateDate of each row is in the plan as UpdateDateBefore.)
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
    (N'21-549', N'10.3.3.38:3490'),   -- Fluke 2638A
    (N'21-649', N'10.3.3.39:3490'),   -- Fluke 2638A
    (N'31-80',  N'10.3.3.42:3490'),   -- GW Instek DAQ-9600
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
    SerialNumber     NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    Connection       NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    IPBefore         NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    IPAfter          NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
    UpdateDateBefore DATETIME2     NULL,
    Action           VARCHAR(10)   NOT NULL,
    Reason           NVARCHAR(400) COLLATE DATABASE_DEFAULT NOT NULL
);

/* one row per active copy of each listed MabaID, or one NOT FOUND row */
INSERT #Plan (MabaID, ID, Model, SerialNumber, Connection, IPBefore, IPAfter, UpdateDateBefore, Action, Reason)
SELECT l.MabaID, md.ID, md.Model, md.SerialNumber, md.Connection, md.IP, l.IP, md.UpdateDate,
       CASE
           WHEN md.ID IS NULL                                  THEN 'REFUSED'
           WHEN COUNT(md.ID) OVER (PARTITION BY l.MabaID) > 1  THEN 'REFUSED'
           WHEN LTRIM(RTRIM(md.IP)) = l.IP                     THEN 'OK'
           WHEN NULLIF(LTRIM(RTRIM(md.IP)), N'') IS NOT NULL   THEN 'REFUSED'
           WHEN taken.ID IS NOT NULL                           THEN 'REFUSED'
           ELSE 'SET'
       END,
       CASE
           WHEN md.ID IS NULL                                  THEN N'no active row with this MabaID'
           WHEN COUNT(md.ID) OVER (PARTITION BY l.MabaID) > 1  THEN N'more than one active row with this MabaID'
           WHEN LTRIM(RTRIM(md.IP)) = l.IP                     THEN N'already holds the listed address'
           WHEN NULLIF(LTRIM(RTRIM(md.IP)), N'') IS NOT NULL   THEN N'already holds a different IP/COM value'
           WHEN taken.ID IS NOT NULL                           THEN CONCAT(N'address already held by active device ', taken.MabaID, N' (ID ', taken.ID, N')')
           ELSE N'IP empty'
       END
FROM @List AS l
LEFT JOIN dbo.MeasurementDevices AS md
       ON md.MabaID = l.MabaID AND md.IsDeleted = 0
OUTER APPLY (SELECT TOP (1) o.ID, o.MabaID
             FROM dbo.MeasurementDevices AS o
             WHERE o.IsDeleted = 0
               AND LTRIM(RTRIM(o.IP)) = l.IP
               AND o.MabaID <> l.MabaID
             ORDER BY o.ID) AS taken;

/* a non-SET row keeps its IP */
UPDATE #Plan SET IPAfter = IPBefore WHERE Action <> 'SET';

IF @Apply = 1
BEGIN
    BEGIN TRAN;

    UPDATE md
    SET    md.IP = p.IPAfter,
           md.UpdateDate = @RunStamp
    FROM   dbo.MeasurementDevices AS md
    JOIN   #Plan AS p ON p.ID = md.ID AND p.Action = 'SET'
    WHERE  md.IsDeleted = 0
      AND  NULLIF(LTRIM(RTRIM(md.IP)), N'') IS NULL;   -- re-checked at write time

    IF @@ROWCOUNT <> (SELECT COUNT(*) FROM #Plan WHERE Action = 'SET')
    BEGIN
        ROLLBACK;
        THROW 51000, 'Row count changed between plan and write - nothing was applied. Re-run the dry run.', 1;
    END

    COMMIT;
END

SELECT DB_NAME()                       AS DatabaseName,
       IIF(@Apply = 1, 'APPLIED', 'DRY RUN') AS Mode,
       @RunStamp                       AS RunStamp,
       p.MabaID, p.ID, p.Model, p.SerialNumber, p.Connection,
       p.IPBefore, p.IPAfter,
       md.IP                           AS IPNow,
       p.UpdateDateBefore,
       p.Action, p.Reason
FROM #Plan AS p
LEFT JOIN dbo.MeasurementDevices AS md ON md.ID = p.ID
ORDER BY CASE p.Action WHEN 'REFUSED' THEN 0 WHEN 'SET' THEN 1 ELSE 2 END, p.MabaID, p.ID;
