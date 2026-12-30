/*
    Clean-LoggerConnectionData                                                          MBA-1129
    ---------------------------------------------------------------------------------------------
    Three fixes to dbo.MeasurementDevices on active rows, now that a logger's COM port is no
    longer saved anywhere (the station finds serial loggers itself):

      IP            A COM port stored in IP is cleared (IP := NULL). IP then holds only network
                    addresses, so the "COM port in IP" special cases in the procedures and the
                    app can go.
      Connection    The free text imported from MABA 2000 becomes one of the two values the
                    logger dialog writes:
                        'RS-232', 'USB'               -> 'COM'
                        'USB + LAN', 'RS-232 + LAN'   -> 'IP' when the row has a network
                                                         address in IP, otherwise 'COM'
                    'COM', 'IP', the sensors' '2W' / '4W' and any other value are not touched.
                    A value is never blanked: GetAllCalibrationDevices hides a logger whose
                    Connection is empty from the logger picker.
      SerialNumber  The Hydra 2625A serials written into the instruments on the bench
                    (2026-12-29, SERIAL command): 21-337 and 21-357 both said 6170000 in the
                    database, and neither instrument had a serial. They now report 0021337 and
                    0021357 in *IDN?, which is what the station matches.

    WHY (read on the local copy of STAGE, 2026-12-29): 11 active rows have a COM port in IP
    (Connection 'COM'; ten 'COM1', one 'COM6' - the dialog's default, not real ports, Jira 39336).
    Free-text Connection on active rows: USB 9, RS-232 6, USB + LAN 1, RS-232 + LAN 1.

    HELD: none. 21-711 (Michell Optidew, 'USB') was held until Nofar answered (Jira 39420): it
    connects through a COM port, so it becomes 'COM' like the other USB rows.

    THE RULE, per row and field, among ACTIVE rows (IsDeleted = 0) only:
      SET       the field is changed to ValueAfter
      OK        already the target value (SerialNumber only)
      HELD      listed in @HoldConnection; not written
      REFUSED   SerialNumber: no active row, more than one active row, or a serial that is
                neither the listed old nor the new value (someone changed it - look first)
    Rows of the serial list are addressed by MabaID, never by ID: the IDs differ between STAGE
    and PROD.

    Idempotent: a second run reports no SET rows and writes nothing.

    Run with @Apply = 0 first and read the plan. @Apply = 1 writes the SET rows in one
    transaction and returns the same plan with ValueNow read back from the table.

    UNDO (every written row of one run has UpdateDate = RunStamp; the old value is ValueBefore):
        UPDATE dbo.MeasurementDevices SET <Field> = <ValueBefore>
        WHERE ID = <ID> AND UpdateDate = '<RunStamp>';
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DROP TABLE IF EXISTS #Plan;

DECLARE @Apply BIT = 0;

DECLARE @Serials TABLE
(
    MabaID       NVARCHAR(100) COLLATE DATABASE_DEFAULT PRIMARY KEY,
    SerialBefore NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL,
    SerialAfter  NVARCHAR(200) COLLATE DATABASE_DEFAULT NOT NULL
);
INSERT @Serials (MabaID, SerialBefore, SerialAfter) VALUES
    (N'21-337', N'6170000', N'0021337'),   -- Hydra 2625A, firmware M5.5.1 A6.00 D1.0
    (N'21-357', N'6170000', N'0021357');   -- Hydra 2625A, firmware M5.5 A4.7 D1.0

DECLARE @HoldConnection TABLE
(
    MabaID NVARCHAR(100) COLLATE DATABASE_DEFAULT PRIMARY KEY,
    Reason NVARCHAR(400) COLLATE DATABASE_DEFAULT NOT NULL
);
-- Empty: the Optidew 21-711 was held here until Nofar answered that it connects through a COM port
-- (Jira 39420), so it maps like any other 'USB' row. Add a row here to keep a device's value.

DECLARE @RunStamp DATETIME2(0) = SYSUTCDATETIME();   -- UTC, like every UpdateDate since MBA-1020

CREATE TABLE #Plan
(
    ID               INT           NULL,
    MabaID           NVARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
    Model            NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    Field            VARCHAR(20)   NOT NULL,
    ValueBefore      NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    ValueAfter       NVARCHAR(200) COLLATE DATABASE_DEFAULT NULL,
    UpdateDateBefore DATETIME2     NULL,
    Action           VARCHAR(10)   NOT NULL,
    Reason           NVARCHAR(400) COLLATE DATABASE_DEFAULT NOT NULL
);

/* IP: a COM port is cleared */
INSERT #Plan (ID, MabaID, Model, Field, ValueBefore, ValueAfter, UpdateDateBefore, Action, Reason)
SELECT md.ID, md.MabaID, md.Model, 'IP', md.IP, NULL, md.UpdateDate, 'SET',
       N'COM port stored in IP'
FROM dbo.MeasurementDevices AS md
WHERE md.IsDeleted = 0
  AND LTRIM(md.IP) LIKE N'COM[0-9]%';

/* Connection: free text -> COM / IP, judged on IP as it will be after the step above */
WITH d AS
(
    SELECT md.ID, md.MabaID, md.Model, md.Connection, md.UpdateDate,
           LTRIM(RTRIM(md.Connection)) AS Conn,
           CASE WHEN LTRIM(md.IP) LIKE N'COM[0-9]%' THEN NULL
                ELSE NULLIF(LTRIM(RTRIM(md.IP)), N'') END AS IpAfter
    FROM dbo.MeasurementDevices AS md
    WHERE md.IsDeleted = 0
      AND LTRIM(RTRIM(md.Connection)) IN (N'RS-232', N'USB', N'USB + LAN', N'RS-232 + LAN')
)
INSERT #Plan (ID, MabaID, Model, Field, ValueBefore, ValueAfter, UpdateDateBefore, Action, Reason)
SELECT d.ID, d.MabaID, d.Model, 'Connection', d.Connection,
       CASE WHEN h.MabaID IS NOT NULL                          THEN d.Connection
            WHEN d.Conn LIKE N'%+ LAN' AND d.IpAfter IS NOT NULL THEN N'IP'
            ELSE N'COM' END,
       d.UpdateDate,
       IIF(h.MabaID IS NOT NULL, 'HELD', 'SET'),
       CASE WHEN h.MabaID IS NOT NULL                          THEN h.Reason
            WHEN d.Conn LIKE N'%+ LAN' AND d.IpAfter IS NOT NULL THEN N'has a network address in IP'
            WHEN d.Conn LIKE N'%+ LAN'                           THEN N'no network address in IP'
            ELSE N'serial connection' END
FROM d
LEFT JOIN @HoldConnection AS h ON h.MabaID = d.MabaID;

/* SerialNumber: the bench-written Hydra serials */
INSERT #Plan (ID, MabaID, Model, Field, ValueBefore, ValueAfter, UpdateDateBefore, Action, Reason)
SELECT md.ID, s.MabaID, md.Model, 'SerialNumber', md.SerialNumber, s.SerialAfter, md.UpdateDate,
       CASE
           WHEN md.ID IS NULL                                 THEN 'REFUSED'
           WHEN COUNT(md.ID) OVER (PARTITION BY s.MabaID) > 1 THEN 'REFUSED'
           WHEN LTRIM(RTRIM(md.SerialNumber)) = s.SerialAfter THEN 'OK'
           WHEN LTRIM(RTRIM(md.SerialNumber)) = s.SerialBefore THEN 'SET'
           ELSE 'REFUSED'
       END,
       CASE
           WHEN md.ID IS NULL                                 THEN N'no active row with this MabaID'
           WHEN COUNT(md.ID) OVER (PARTITION BY s.MabaID) > 1 THEN N'more than one active row with this MabaID'
           WHEN LTRIM(RTRIM(md.SerialNumber)) = s.SerialAfter THEN N'already the written serial'
           WHEN LTRIM(RTRIM(md.SerialNumber)) = s.SerialBefore THEN N'serial written into the instrument 2026-12-29'
           ELSE CONCAT(N'serial is not the listed old value ', s.SerialBefore)
       END
FROM @Serials AS s
LEFT JOIN dbo.MeasurementDevices AS md
       ON md.MabaID = s.MabaID AND md.IsDeleted = 0;

/* a non-SET serial row keeps its value */
UPDATE #Plan SET ValueAfter = ValueBefore WHERE Field = 'SerialNumber' AND Action <> 'SET';

IF @Apply = 1
BEGIN
    DECLARE @Expected INT, @Done INT;

    BEGIN TRAN;

    SELECT @Expected = COUNT(*) FROM #Plan WHERE Field = 'IP' AND Action = 'SET';
    UPDATE md
    SET    md.IP = NULL,
           md.UpdateDate = @RunStamp
    FROM   dbo.MeasurementDevices AS md
    JOIN   #Plan AS p ON p.ID = md.ID AND p.Field = 'IP' AND p.Action = 'SET'
    WHERE  md.IsDeleted = 0
      AND  LTRIM(md.IP) LIKE N'COM[0-9]%';                     -- re-checked at write time
    SET @Done = @@ROWCOUNT;
    IF @Done <> @Expected
    BEGIN
        ROLLBACK;
        THROW 51000, 'IP: row count changed between plan and write - nothing was applied. Re-run the dry run.', 1;
    END

    SELECT @Expected = COUNT(*) FROM #Plan WHERE Field = 'Connection' AND Action = 'SET';
    UPDATE md
    SET    md.Connection = p.ValueAfter,
           md.UpdateDate = @RunStamp
    FROM   dbo.MeasurementDevices AS md
    JOIN   #Plan AS p ON p.ID = md.ID AND p.Field = 'Connection' AND p.Action = 'SET'
    WHERE  md.IsDeleted = 0
      AND  md.Connection = p.ValueBefore;                      -- re-checked at write time
    SET @Done = @@ROWCOUNT;
    IF @Done <> @Expected
    BEGIN
        ROLLBACK;
        THROW 51000, 'Connection: row count changed between plan and write - nothing was applied. Re-run the dry run.', 1;
    END

    SELECT @Expected = COUNT(*) FROM #Plan WHERE Field = 'SerialNumber' AND Action = 'SET';
    UPDATE md
    SET    md.SerialNumber = p.ValueAfter,
           md.UpdateDate = @RunStamp
    FROM   dbo.MeasurementDevices AS md
    JOIN   #Plan AS p ON p.ID = md.ID AND p.Field = 'SerialNumber' AND p.Action = 'SET'
    WHERE  md.IsDeleted = 0
      AND  LTRIM(RTRIM(md.SerialNumber)) = LTRIM(RTRIM(p.ValueBefore));  -- re-checked at write time
    SET @Done = @@ROWCOUNT;
    IF @Done <> @Expected
    BEGIN
        ROLLBACK;
        THROW 51000, 'SerialNumber: row count changed between plan and write - nothing was applied. Re-run the dry run.', 1;
    END

    COMMIT;
END

SELECT DB_NAME()                             AS DatabaseName,
       IIF(@Apply = 1, 'APPLIED', 'DRY RUN') AS Mode,
       @RunStamp                             AS RunStamp,
       p.MabaID, p.ID, p.Model, p.Field,
       p.ValueBefore, p.ValueAfter,
       CASE p.Field WHEN 'IP'           THEN md.IP
                    WHEN 'Connection'   THEN md.Connection
                    WHEN 'SerialNumber' THEN md.SerialNumber END AS ValueNow,
       p.UpdateDateBefore,
       p.Action, p.Reason
FROM #Plan AS p
LEFT JOIN dbo.MeasurementDevices AS md ON md.ID = p.ID
ORDER BY CASE p.Action WHEN 'REFUSED' THEN 0 WHEN 'SET' THEN 1 WHEN 'HELD' THEN 2 ELSE 3 END,
         p.Field, p.MabaID, p.ID;
