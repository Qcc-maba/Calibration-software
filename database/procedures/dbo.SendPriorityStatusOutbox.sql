/*
    dbo.SendPriorityStatusOutbox                                                       MBA-911
    ---------------------------------------------------------------------------------------------
    Phase 3: writes the calibration steps the app reported (dbo.PriorityStatusOutbox, State
    'Pending') into Priority, and collects Priority's answer for the ones already written.

        @Apply = 0 : dry run (default). Reads Priority, shows what would be sent and what Priority
                     answered so far. Writes nothing, here or in Priority.
        @Apply = 1 : does it. Sends only while dbo.PriorityStatusWriteMode is 'Send'; the answers are
                     collected in every mode, so switching back to ReportOnly or Off never strands a
                     row that was already sent.

    WHERE IT WRITES: priority_kyul.dbo.MBA_CALIBLOAD_INIT, the table the MABA 2000 workstations write
    to. From there our rows take exactly the lab's path: the UpdateDocPriority job copies them into
    priority_kyul.dbo.MBA_CALIBLOAD, to_priority_MBA_CALIBLOAD pushes them into
    amaba.dbo.MBA_CALIBLOAD (LSTATCODE 10, with EXTKEY = the priority_kyul row), and Priority's own
    loader marks them 20 (loaded into MBA_CALIBSTATSLOG) or 30 (rejected). Priority assigns KLINE.

    WHICH SERVER: the linked server in dbo.PriorityLinkedServer (MBA-1028), never a name in this
    file. dbo.GetPriorityLinkedServer refuses a link to live Priority from any database but
    CalibratorProd, so STAGE writes to priority-test only.

    NO DUPLICATES IN PRIORITY. A workstation's rows are told apart by COMPUTER_NAME plus its own
    running number in CALIBLOAD. The sender is one more "workstation": COMPUTER_NAME =
    'CalibratorApp-' + DB_NAME(), and CALIBLOAD = our OutboxId. Before writing, it looks for that pair
    on the Priority server; a row that is already there (written by a run that failed before it could
    mark it Sent) is marked Sent instead of being written again. The database name keeps STAGE's and
    PROD's numbers apart even after priority-test is refreshed from production.

    ONE CALIBRATION AT A TIME, IN ORDER. Rows go out in OutboxId order. When a row of a Doc cannot
    be sent, the Doc's later rows wait, so Priority never gets an H1 whose GR is missing. A Doc with a
    row Priority rejected is held as a whole: a person decides (see the outbox's notes).

    OWNERSHIP, AGAIN. dbo.RecordPriorityStatusEvent checks ownership against the hourly mirror of
    Priority's log. Before sending a Doc's AC, the sender reads that Doc's log live, and the log of
    every live (not cancelled) service call with the same MABA number: our device row can keep a
    cancelled DOC whose replacement MABA 2000 works on (MBA-1073), and Priority's loader follows the
    MABA number too. Any step there that is not one of Priority's own means MABA 2000 started on it
    after all, and the Doc's pending rows are refused ('OwnedByMABA2000'), not sent.

    PRIORITY'S ANSWER. Its loader (MBA_LOADCALIBLOAD) marks a row 20 or 30 and logs why it refused
    one in amaba.dbo.MBA_CALIBLOADLOG; the reason is kept in SendError. It retries a refused row for
    72 hours, so Rejected rows are asked again for four days and turn Loaded if a retry passes.

    WHAT EACH COLUMN GETS, following what the workstations write (PROD, 30 days to 2026-11-17):
        CALIBLOAD      OutboxId                 COMPUTER_NAME  'CalibratorApp-' + DB_NAME()
        MBANUM         the MABA report number   UPDATEMABANUM  the update report number, or NULL
        DOC            Priority's calibration   STATCODE       the code
        USERLOGIN      the user's first + last name, Hebrew, at most 20 characters (Priority's own
        AUTHNAME       user names are spelled that way on the workstations); '' / ' ' without a user
        CDATE / UDATE  EventAt (stored in UTC, MBA-1020) as Priority's minutes since 1988-01-01 in local
                   time, like the lab's
        FDATE 0, LSTATCODE ''                      as the workstations leave them
        MBA_STATUSNAME the calibration conclusion (outbox Conclusion: 99 / 37 / 38 / 39 / 40 / 45, MBA-1074) on GR, UG and the
                       H1 / H2 after them, '' otherwise. Priority checks it is a customer number;
                       '' passes (an empty customer exists).
        NEXTCALIBDATE  AC: CDATE + 732 days, the lab's placeholder; GR, CD: the device row's
                       NextCalibrationDate (0 when unknown); other codes: 0
        MEMO, PARTMODEL, MNFCTRNAME, MNFCTRCODE   left to the table's defaults. MEMO does not travel
                       on to Priority; the other three are filled by the lab for some rows only.

    WHICH NAME FOR PRIORITY'S TABLES. Every read is an OPENQUERY and the one write an INSERT, both
    built dynamically with the link from dbo.GetPriorityLinkedServer, as database/CLAUDE.md allows
    "where the SQL is already dynamic". No prio.* synonym: the INSERT goes to priority_kyul, which
    dbo.SetPriorityLinkedServer's synonym list (amaba only) does not cover, and its values must go
    as NVARCHAR parameters so the link converts the Hebrew name to the remote code page.

    NEVER INSIDE A TRANSACTION. Each INSERT into Priority commits on its own (as the workstations'
    do), so a failure leaves the rows before it sent. A surrounding transaction would make every
    INSERT a distributed transaction, which the link does not support; the procedure refuses.

    Concurrency: one run at a time (application lock); a second run returns 'Busy' and does nothing.

    Run every few minutes by the SQL Agent job in database/jobs/Setup-SqlAgentJobs.sql.
*/
/*
    QUOTED_IDENTIFIER / ANSI_NULLS must be ON: this procedure updates dbo.PriorityStatusOutbox, which
    has filtered indexes. See dbo.PriorityStatusOutbox.table.sql.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

CREATE OR ALTER PROCEDURE dbo.SendPriorityStatusOutbox
    @Apply     BIT = 0,
    @BatchSize INT = 200,
    @ShowRows  BIT = 1      /* 0: only the one summary row (for INSERT ... EXEC, the job, the tests) */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @@TRANCOUNT > 0
        THROW 51030, N'dbo.SendPriorityStatusOutbox must not run inside a transaction: every write to Priority commits on its own.', 1;
    /* The batch's ids and MABA numbers are spliced into OPENQUERY text, which is capped at 8 KB:
       200 MABA numbers (quoted twice, up to ~25 characters each) stay well under it. */
    IF @BatchSize IS NULL OR @BatchSize < 1 OR @BatchSize > 200
        THROW 51031, N'@BatchSize must be between 1 and 200 (the OPENQUERY text is capped at 8 KB).', 1;

    DECLARE @Mode VARCHAR(12) = (SELECT Mode FROM dbo.PriorityStatusWriteMode WHERE Id = 1);

    DECLARE @rc INT;
    EXEC @rc = sys.sp_getapplock @Resource = N'SendPriorityStatusOutbox', @LockMode = 'Exclusive',
                                 @LockOwner = 'Session', @LockTimeout = 0;
    IF @rc < 0
    BEGIN
        SELECT Outcome = 'Busy', Mode = @Mode;
        RETURN;
    END

    BEGIN TRY
        DECLARE @Link NVARCHAR(258);
        EXEC dbo.GetPriorityLinkedServer @QuotedName = @Link OUTPUT;   /* throws 51020 / 51021 */

        DECLARE @Computer VARCHAR(50) = 'CalibratorApp-' + DB_NAME(),
                @Sql      NVARCHAR(MAX), @Remote NVARCHAR(MAX), @List NVARCHAR(MAX);

        /* ====================================================================================
           A. Priority's answers for the rows already sent.
           ==================================================================================== */
        CREATE TABLE #Answer (OutboxId INT NOT NULL, InitKline INT NULL, LoadId INT NULL, LoadStat VARCHAR(2) NULL,
                              ErrDes NVARCHAR(400) NULL);
        CREATE TABLE #Ids (OutboxId INT NOT NULL PRIMARY KEY, Batch INT NOT NULL, WasState VARCHAR(12) NOT NULL);

        /* Rejected rows are asked again for four days: Priority's loader retries a rejected row for
           72 hours (MBA_LOADCALIBLOAD), so one it loads on a retry turns Loaded here, and its Doc
           is no longer held. */
        INSERT INTO #Ids (OutboxId, Batch, WasState)
        SELECT OutboxId, (ROW_NUMBER() OVER (ORDER BY OutboxId) - 1) / 500, State
        FROM dbo.PriorityStatusOutbox
        WHERE State = 'Sent'
           OR (State = 'Rejected' AND SentAt > DATEADD(DAY, -4, SYSUTCDATETIME()));

        DECLARE @Batch INT = 0, @Batches INT = (SELECT ISNULL(MAX(Batch) + 1, 0) FROM #Ids);
        WHILE @Batch < @Batches
        BEGIN
            SET @List = STUFF((SELECT N',' + CAST(OutboxId AS NVARCHAR(12)) FROM #Ids
                               WHERE Batch = @Batch ORDER BY OutboxId FOR XML PATH('')), 1, 1, N'');
            /* The loader writes why it refused a row to amaba.dbo.MBA_CALIBLOADLOG (EXTKEY = the
               priority_kyul load id), in visual order; turned readable when it is stored below. */
            SET @Remote = N'SELECT i.CALIBLOAD, i.KLINE, k.CALIBLOAD AS LOADID, a.LSTATCODE, '
                        + N'CASE WHEN a.LSTATCODE = ''30'' THEN (SELECT TOP (1) CAST(g.ERRDES AS NVARCHAR(400)) '
                        + N'FROM amaba.dbo.MBA_CALIBLOADLOG AS g WHERE g.EXTKEY = k.CALIBLOAD ORDER BY g.FKLINE DESC) END AS ERRDES '
                        + N'FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i '
                        + N'LEFT JOIN priority_kyul.dbo.MBA_CALIBLOAD AS k ON k.KLINE = i.KLINE '
                        + N'LEFT JOIN amaba.dbo.MBA_CALIBLOAD AS a ON a.EXTKEY = k.CALIBLOAD '
                        + N'WHERE i.COMPUTER_NAME = ''' + @Computer + N''' AND i.CALIBLOAD IN (' + @List + N')';
            SET @Sql = N'INSERT INTO #Answer (OutboxId, InitKline, LoadId, LoadStat, ErrDes) '
                     + N'SELECT CALIBLOAD, KLINE, LOADID, LSTATCODE, ERRDES FROM OPENQUERY(' + @Link + N', '''
                     + REPLACE(@Remote, N'''', N'''''') + N''')';
            EXEC sys.sp_executesql @Sql;
            SET @Batch += 1;
        END

        /* One answer per row; a 30 anywhere wins over a 20, which wins over still waiting. */
        SELECT OutboxId,
               InitKline = MAX(InitKline),
               LoadId    = MAX(LoadId),
               Answer    = CASE WHEN MAX(CASE WHEN LoadStat = '30' THEN 1 ELSE 0 END) = 1 THEN 'Rejected'
                                WHEN MAX(CASE WHEN LoadStat = '20' THEN 1 ELSE 0 END) = 1 THEN 'Loaded' END,
               ErrDes    = MAX(ErrDes)
        INTO #Answered
        FROM #Answer GROUP BY OutboxId;

        /* Counted against what each row was before this run: a row still rejected is not news. */
        DECLARE @NowLoaded INT = (SELECT COUNT(*) FROM #Answered AS a JOIN #Ids AS s ON s.OutboxId = a.OutboxId
                                  WHERE a.Answer = 'Loaded'),
                @NowRejected INT = (SELECT COUNT(*) FROM #Answered AS a JOIN #Ids AS s ON s.OutboxId = a.OutboxId
                                    WHERE a.Answer = 'Rejected' AND s.WasState = 'Sent'),
                @SentMissing INT = (SELECT COUNT(*) FROM #Ids AS s WHERE s.WasState = 'Sent' AND NOT EXISTS
                                       (SELECT 1 FROM #Answered AS a WHERE a.OutboxId = s.OutboxId));

        IF @Apply = 1
            UPDATE o
            SET PriorityInitKline = a.InitKline,
                PriorityLoadId    = a.LoadId,
                State             = ISNULL(a.Answer, o.State),
                AnsweredAt        = CASE WHEN a.Answer IS NULL THEN o.AnsweredAt
                                         WHEN a.Answer = o.State THEN o.AnsweredAt
                                         ELSE SYSUTCDATETIME() END,
                SendError         = CASE WHEN a.Answer = 'Rejected'
                                         /* The loader stores its message wholly reversed except the
                                            Latin / digit runs (".תכרעמב םייק אל FX ..."): reverse it
                                            all, then put those runs back (checked on priority-test). */
                                         THEN LEFT(N'RejectedByPriority: '
                                                   + ISNULL(dbo.fnUnreverseVisualText(REVERSE(a.ErrDes)), N'(no reason logged)'), 400)
                                         WHEN a.Answer = 'Loaded' THEN NULL
                                         ELSE o.SendError END
            FROM dbo.PriorityStatusOutbox AS o
            JOIN #Answered AS a ON a.OutboxId = o.OutboxId
            WHERE o.State IN ('Sent', 'Rejected');

        /* ====================================================================================
           B. Send what is pending.
           ==================================================================================== */
        CREATE TABLE #Cand
        (
            Seq          INT IDENTITY(1, 1) PRIMARY KEY,
            OutboxId     INT           NOT NULL,
            Doc          INT           NOT NULL,
            StatusCode   CHAR(2)       NOT NULL,
            MbaNum       NVARCHAR(100) NULL,
            UpdNum       NVARCHAR(16)  NULL,
            UserName     NVARCHAR(20)  NOT NULL,
            CDate        INT           NOT NULL,
            NextCal      INT           NOT NULL,
            Conclusion   VARCHAR(16)   NOT NULL,
            Action_      VARCHAR(20)   NULL,
            Detail       NVARCHAR(400) NULL
        );

        /* Held: a Doc with a row Priority rejected waits for a person, so its rows stay out of the
           batch. Rows that could not go before (SendError set: an error, a wait, a failed write)
           come after fresh ones, so stuck rows never fill the batch and stop all sending. The batch
           is then sent in OutboxId order (#Cand.Seq), and a row whose Doc has an earlier Pending
           row outside the batch waits (below). */
        DECLARE @Held INT = (SELECT COUNT(*) FROM dbo.PriorityStatusOutbox AS o
                             WHERE o.State = 'Pending'
                               AND EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS h WHERE h.Doc = o.Doc AND h.State = 'Rejected'));

        /* Blocked: a Doc whose earliest Pending row cannot be written as the data stands now (no
           MABA number, or one too long). Like held Docs, it stays out of the batch - otherwise these
           rows, with the lowest ids, would fill every batch and starve the rows waiting for a retry
           after a failed write. Worked out from the device row on every run, so a Doc comes back by
           itself once its number is fixed. A later row that cannot be written is caught in the batch
           below, and becomes the earliest once the rows before it are sent. */
        SELECT f.Doc, f.OutboxId,
               Detail = CASE WHEN m.MbaNum IS NULL THEN N'NoMbaNumber: the device row has no MABA report number yet.'
                             WHEN LEN(m.MbaNum) > 20 THEN N'MbaNumberTooLong: MBANUM takes 20 characters.'
                             ELSE N'UpdateNumberTooLong: UPDATEMABANUM takes 6 characters.' END
        INTO #Blocked
        FROM (SELECT o.Doc, o.OutboxId, o.OrderDetailsItemId, o.MbaReportNumber, o.UpdateReportNumber,
                     ROW_NUMBER() OVER (PARTITION BY o.Doc ORDER BY o.OutboxId) AS rn
              FROM dbo.PriorityStatusOutbox AS o
              WHERE o.State = 'Pending') AS f
        OUTER APPLY (SELECT TOP (1) d.MbaReportNumber FROM dbo.OrderDetailsItems AS d
                     WHERE d.OrderDetailsItemId = f.OrderDetailsItemId AND d.Doc = f.Doc AND d.IsDeleted = 0
                     ORDER BY d.OrderDetailId) AS i
        CROSS APPLY (SELECT COALESCE(NULLIF(LTRIM(RTRIM(f.MbaReportNumber)), N''),
                                     NULLIF(LTRIM(RTRIM(i.MbaReportNumber)), N'')) AS MbaNum) AS m
        WHERE f.rn = 1
          AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS h WHERE h.Doc = f.Doc AND h.State = 'Rejected')
          AND (m.MbaNum IS NULL OR LEN(m.MbaNum) > 20 OR LEN(f.UpdateReportNumber) > 6);

        DECLARE @Blocked INT = (SELECT COUNT(*) FROM dbo.PriorityStatusOutbox AS o
                                WHERE o.State = 'Pending' AND o.Doc IN (SELECT Doc FROM #Blocked));

        IF @Mode = 'Send'
            INSERT INTO #Cand (OutboxId, Doc, StatusCode, MbaNum, UpdNum, UserName, CDate, NextCal, Conclusion)
            SELECT x.OutboxId, x.Doc, x.StatusCode, x.MbaNum, x.UpdNum, x.UserName, x.CDate, x.NextCal, x.Conclusion
            FROM (
                SELECT TOP (@BatchSize)
                       o.OutboxId, o.Doc, o.StatusCode,
                       /* a blank number on the outbox row must not hide the one the device row has now */
                       COALESCE(NULLIF(LTRIM(RTRIM(o.MbaReportNumber)), N''), NULLIF(LTRIM(RTRIM(i.MbaReportNumber)), N'')) AS MbaNum,
                       o.UpdateReportNumber AS UpdNum,
                       LEFT(LTRIM(RTRIM(CONCAT(u.FirstName, N' ', u.LastName))), 20) AS UserName,
                       /* MBA-1020: EventAt is UTC; Priority gets local minutes. NextCalibrationDate is a day. */
                       dbo.fnUtcToPriorityMinutes(o.EventAt) AS CDate,
                       CASE o.StatusCode
                           WHEN 'AC' THEN dbo.fnUtcToPriorityMinutes(o.EventAt) + 732 * 1440
                           WHEN 'GR' THEN ISNULL(dbo.fnDateToPriorityMinutes(CAST(i.NextCalibrationDate AS DATE)), 0)
                           WHEN 'CD' THEN ISNULL(dbo.fnDateToPriorityMinutes(CAST(i.NextCalibrationDate AS DATE)), 0)
                           ELSE 0
                       END AS NextCal,
                       ISNULL(o.Conclusion, '') AS Conclusion
                FROM dbo.PriorityStatusOutbox AS o
                /* One device row: OrderDetailsItemId alone is not unique (database/CLAUDE.md). */
                OUTER APPLY (SELECT TOP (1) d.MbaReportNumber, d.NextCalibrationDate
                             FROM dbo.OrderDetailsItems AS d
                             WHERE d.OrderDetailsItemId = o.OrderDetailsItemId AND d.Doc = o.Doc AND d.IsDeleted = 0
                             ORDER BY d.OrderDetailId) AS i
                LEFT JOIN dbo.Users AS u ON u.ID = o.UserId
                WHERE o.State = 'Pending'
                  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS h WHERE h.Doc = o.Doc AND h.State = 'Rejected')
                  AND NOT EXISTS (SELECT 1 FROM #Blocked AS b WHERE b.Doc = o.Doc)
                ORDER BY CASE WHEN o.SendError IS NULL THEN 0 ELSE 1 END, o.OutboxId
            ) AS x
            ORDER BY x.OutboxId;

        /* What cannot be written as it is. */
        UPDATE #Cand SET Action_ = 'Error',
               Detail = CASE WHEN MbaNum IS NULL THEN N'NoMbaNumber: the device row has no MABA report number yet.'
                             WHEN LEN(MbaNum) > 20 THEN N'MbaNumberTooLong: MBANUM takes 20 characters.'
                             WHEN LEN(UpdNum) > 6 THEN N'UpdateNumberTooLong: UPDATEMABANUM takes 6 characters.' END
        WHERE Action_ IS NULL AND (MbaNum IS NULL OR LEN(MbaNum) > 20 OR LEN(UpdNum) > 6);

        /* Already on the Priority server: a run that wrote it but could not mark it. Checked BEFORE
           ownership: Priority's jobs move such an AC into its log within minutes, and the ownership
           check would then take the app's own AC for MABA 2000's. */
        CREATE TABLE #There (OutboxId INT NOT NULL PRIMARY KEY);
        SET @List = STUFF((SELECT N',' + CAST(OutboxId AS NVARCHAR(12)) FROM #Cand
                           WHERE Action_ IS NULL ORDER BY OutboxId FOR XML PATH('')), 1, 1, N'');
        IF @List IS NOT NULL
        BEGIN
            SET @Remote = N'SELECT DISTINCT CALIBLOAD FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT '
                        + N'WHERE COMPUTER_NAME = ''' + @Computer + N''' AND CALIBLOAD IN (' + @List + N')';
            SET @Sql = N'INSERT INTO #There (OutboxId) SELECT CALIBLOAD FROM OPENQUERY(' + @Link + N', '''
                     + REPLACE(@Remote, N'''', N'''''') + N''')';
            EXEC sys.sp_executesql @Sql;
        END
        UPDATE c SET Action_ = 'AlreadyThere' FROM #Cand AS c JOIN #There AS t ON t.OutboxId = c.OutboxId;

        /* Ownership, read live for every Doc whose AC is about to go out (not one already there). */
        CREATE TABLE #Live (Doc INT NOT NULL, StatusCode NVARCHAR(10) NULL);
        SET @List = STUFF((SELECT DISTINCT N',' + CAST(Doc AS NVARCHAR(12)) FROM #Cand
                           WHERE StatusCode = 'AC' AND Action_ IS NULL FOR XML PATH('')), 1, 1, N'');
        IF @List IS NOT NULL
        BEGIN
            SET @Remote = N'SELECT l.DOC, s.STATCODE FROM amaba.dbo.MBA_CALIBSTATSLOG AS l '
                        + N'LEFT JOIN amaba.dbo.MBA_CALIBSTATUSES AS s ON s.CALIBSTATUSES = l.CALIBSTATUSES '
                        + N'WHERE l.DOC IN (' + @List + N')';
            SET @Sql = N'INSERT INTO #Live (Doc, StatusCode) SELECT DOC, STATCODE FROM OPENQUERY(' + @Link
                     + N', ''' + REPLACE(@Remote, N'''', N'''''') + N''')';
            EXEC sys.sp_executesql @Sql;
        END

        /* The same calibration under another service call. When Priority cancels a call and opens a
           replacement, our device row can keep the cancelled DOC (MBA-1073), and MABA 2000 works on
           the replacement. Priority's loader follows the MABA number (DOCUPD), so the check does
           too: the log of every live call with the same MABA number counts against our Doc. */
        CREATE TABLE #LiveByNum (MbaNum NVARCHAR(100) NOT NULL, StatusCode NVARCHAR(10) NULL);
        SET @List = STUFF((SELECT DISTINCT N',''' + REPLACE(MbaNum, N'''', N'''''') + N'''' FROM #Cand
                           WHERE StatusCode = 'AC' AND Action_ IS NULL FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 1, N'');
        IF @List IS NOT NULL
        BEGIN
            SET @Remote = N'SELECT m.MBANUM, s.STATCODE FROM amaba.dbo.MBA_DOCUMENTS AS m '
                        + N'JOIN amaba.dbo.SERVCALLS AS sc ON sc.DOC = m.DOC '
                        + N'JOIN amaba.dbo.CALLSTATUSES AS cs ON cs.CALLSTATUS = sc.CALLSTATUS '
                        + N'JOIN amaba.dbo.MBA_CALIBSTATSLOG AS l ON l.DOC = m.DOC '
                        + N'LEFT JOIN amaba.dbo.MBA_CALIBSTATUSES AS s ON s.CALIBSTATUSES = l.CALIBSTATUSES '
                        + N'WHERE cs.CANCEL <> ''Y'' AND m.MBANUM IN (' + @List + N')';
            SET @Sql = N'INSERT INTO #LiveByNum (MbaNum, StatusCode) SELECT MBANUM, STATCODE FROM OPENQUERY(' + @Link
                     + N', ''' + REPLACE(@Remote, N'''', N'''''') + N''')';
            EXEC sys.sp_executesql @Sql;

            INSERT INTO #Live (Doc, StatusCode)
            SELECT DISTINCT c.Doc, n.StatusCode
            FROM #LiveByNum AS n
            JOIN #Cand AS c ON c.MbaNum = n.MbaNum COLLATE DATABASE_DEFAULT
            WHERE c.StatusCode = 'AC' AND c.Action_ IS NULL;
        END

        /* Fails closed, like dbo.RecordPriorityStatusEvent: a code not known to be Priority's own is MABA 2000's. */
        SELECT DISTINCT l.Doc INTO #Taken
        FROM #Live AS l
        WHERE NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusCodes AS c
                          WHERE c.StatusCode = l.StatusCode COLLATE DATABASE_DEFAULT AND c.WrittenBy = 'Priority');

        UPDATE c SET Action_ = 'Refuse', Detail = N'OwnedByMABA2000: Priority''s log shows MABA 2000 working on this calibration.'
        FROM #Cand AS c JOIN #Taken AS t ON t.Doc = c.Doc
        WHERE c.Action_ IS NULL OR c.Action_ = 'Error';

        /* In order, per Doc: a Doc stops at its first row that cannot go - one in this batch that
           cannot be written, or an earlier Pending row the batch left out. */
        UPDATE c SET Action_ = 'Waits', Detail = N'WaitsForEarlierStep: an earlier step of this calibration has not been sent.'
        FROM #Cand AS c
        WHERE c.Action_ IS NULL
          AND EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS p
                      WHERE p.Doc = c.Doc AND p.State = 'Pending' AND p.OutboxId < c.OutboxId
                        AND NOT EXISTS (SELECT 1 FROM #Cand AS e
                                        WHERE e.OutboxId = p.OutboxId
                                          AND (e.Action_ IS NULL OR e.Action_ = 'AlreadyThere')));

        UPDATE #Cand SET Action_ = 'Send' WHERE Action_ IS NULL;

        DECLARE @ToSend INT = (SELECT COUNT(*) FROM #Cand WHERE Action_ = 'Send'), @Sent INT = 0, @Failed INT = 0;

        IF @Apply = 1
        BEGIN
            /* Refused at send time: the whole Doc, as dbo.RecordPriorityStatusEvent would have. */
            UPDATE o SET State = 'Refused', Reason = 'OwnedByMABA2000'
            FROM dbo.PriorityStatusOutbox AS o
            WHERE o.State = 'Pending' AND o.Doc IN (SELECT Doc FROM #Cand WHERE Action_ = 'Refuse');

            UPDATE o SET State = 'Sent', SentAt = SYSUTCDATETIME(), SendError = NULL
            FROM dbo.PriorityStatusOutbox AS o JOIN #Cand AS c ON c.OutboxId = o.OutboxId
            WHERE c.Action_ = 'AlreadyThere' AND o.State = 'Pending';

            UPDATE o SET SendError = c.Detail
            FROM dbo.PriorityStatusOutbox AS o JOIN #Cand AS c ON c.OutboxId = o.OutboxId
            WHERE c.Action_ IN ('Error', 'Waits') AND o.State = 'Pending';

            /* Held rows are not in the batch; say why on them once. */
            UPDATE o SET SendError = N'HeldAfterRejection: Priority rejected an earlier step of this calibration.'
            FROM dbo.PriorityStatusOutbox AS o
            WHERE o.State = 'Pending'
              AND EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox AS h WHERE h.Doc = o.Doc AND h.State = 'Rejected')
              AND ISNULL(o.SendError, N'') NOT LIKE N'HeldAfterRejection%';

            /* Blocked Docs: the earliest row says why, the rest wait for it. Written only on a change. */
            UPDATE o
            SET SendError = CASE WHEN o.OutboxId = b.OutboxId THEN b.Detail
                                 ELSE N'WaitsForEarlierStep: an earlier step of this calibration has not been sent.' END
            FROM dbo.PriorityStatusOutbox AS o
            JOIN #Blocked AS b ON b.Doc = o.Doc
            WHERE o.State = 'Pending'
              AND ISNULL(o.SendError, N'') <> CASE WHEN o.OutboxId = b.OutboxId THEN b.Detail
                                                   ELSE N'WaitsForEarlierStep: an earlier step of this calibration has not been sent.' END;

            DECLARE @Seq INT = 0, @OutboxId INT, @Doc INT, @Code CHAR(2), @MbaNum NVARCHAR(100),
                    @UpdNum NVARCHAR(16), @User NVARCHAR(20), @CDate INT, @NextCal INT, @StatusName VARCHAR(16),
                    @Insert NVARCHAR(MAX);

            /* The remote INSERT takes its values as NVARCHAR parameters, so the Hebrew user name is
               converted to the remote column's Hebrew code page by the link, not to this database's
               Latin one. */
            SET @Insert = N'INSERT INTO ' + @Link + N'.priority_kyul.dbo.MBA_CALIBLOAD_INIT '
                        + N'(CALIBLOAD, MBANUM, UPDATEMABANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, '
                        + N'CDATE, UDATE, FDATE, LSTATCODE, COMPUTER_NAME, AUTHNAME, NEXTCALIBDATE) '
                        + N'VALUES (@OutboxId, @MbaNum, @UpdNum, @Doc, @StatusName, @User, @Code, '
                        + N'@CDate, @CDate, 0, '''', @Computer, @Auth, @NextCal);';

            WHILE 1 = 1
            BEGIN
                SELECT TOP (1) @Seq = Seq, @OutboxId = OutboxId, @Doc = Doc, @Code = StatusCode,
                               @MbaNum = MbaNum, @UpdNum = UpdNum, @User = UserName, @CDate = CDate,
                               @NextCal = NextCal, @StatusName = Conclusion
                FROM #Cand WHERE Seq > @Seq AND Action_ = 'Send' ORDER BY Seq;
                IF @@ROWCOUNT = 0 BREAK;

                /* An earlier row of this Doc failed in this run. */
                IF EXISTS (SELECT 1 FROM #Cand WHERE Doc = @Doc AND Seq < @Seq AND Action_ = 'Failed')
                BEGIN
                    UPDATE #Cand SET Action_ = 'Waits', Detail = N'WaitsForEarlierStep: an earlier step of this calibration failed to send.' WHERE Seq = @Seq;
                    UPDATE dbo.PriorityStatusOutbox SET SendError = N'WaitsForEarlierStep: an earlier step of this calibration failed to send.'
                    WHERE OutboxId = @OutboxId AND State = 'Pending';
                    CONTINUE;
                END

                BEGIN TRY
                    EXEC sys.sp_executesql @Insert,
                        N'@OutboxId INT, @MbaNum NVARCHAR(100), @UpdNum NVARCHAR(16), @Doc INT, @User NVARCHAR(20),
                          @Code CHAR(2), @CDate INT, @Computer VARCHAR(50), @Auth NVARCHAR(20), @NextCal INT,
                          @StatusName VARCHAR(16)',
                        @OutboxId = @OutboxId, @MbaNum = @MbaNum, @UpdNum = @UpdNum, @Doc = @Doc,
                        @User = @User, @Code = @Code, @CDate = @CDate, @Computer = @Computer,
                        @Auth = @User, @NextCal = @NextCal, @StatusName = @StatusName;
                    /* AUTHNAME is NOT NULL with a ' ' default; the workstations put the user there too. */

                    UPDATE dbo.PriorityStatusOutbox
                    SET State = 'Sent', SentAt = SYSUTCDATETIME(), SendAttempts += 1, SendError = NULL
                    WHERE OutboxId = @OutboxId;
                    SET @Sent += 1;
                END TRY
                BEGIN CATCH
                    DECLARE @Err NVARCHAR(400) = LEFT(N'SendFailed: ' + ERROR_MESSAGE(), 400);
                    UPDATE dbo.PriorityStatusOutbox SET SendAttempts += 1, SendError = @Err WHERE OutboxId = @OutboxId;
                    UPDATE #Cand SET Action_ = 'Failed', Detail = @Err WHERE Seq = @Seq;
                    SET @Failed += 1;
                END CATCH
            END
        END

        /* ====================================================================================
           C. Report.
           ==================================================================================== */
        SELECT Outcome          = CASE WHEN @Apply = 1 THEN 'Applied' ELSE 'DryRun' END,
               Mode             = @Mode,
               Computer         = @Computer,
               SentAwaiting     = (SELECT COUNT(*) FROM #Ids WHERE WasState = 'Sent'),
               NowLoaded        = @NowLoaded,
               NowRejected      = @NowRejected,
               SentNotFound     = @SentMissing,
               Candidates       = (SELECT COUNT(*) FROM #Cand),
               ToSend           = @ToSend,
               Sent             = @Sent,
               Failed           = @Failed,
               AlreadyThere     = (SELECT COUNT(*) FROM #Cand WHERE Action_ = 'AlreadyThere'),
               RefusedMABA2000  = (SELECT COUNT(*) FROM #Cand WHERE Action_ = 'Refuse'),
               HeldOrError      = @Held + @Blocked + (SELECT COUNT(*) FROM #Cand WHERE Action_ IN ('Error', 'Waits'));

        IF @ShowRows = 1
            SELECT TOP (50) OutboxId, Doc, StatusCode, Action_, MbaNum, UserName, CDate, NextCal, Detail
            FROM #Cand ORDER BY Seq;

        EXEC sys.sp_releaseapplock @Resource = N'SendPriorityStatusOutbox', @LockOwner = 'Session';
    END TRY
    BEGIN CATCH
        IF APPLOCK_MODE('public', N'SendPriorityStatusOutbox', 'Session') <> 'NoLock'
            EXEC sys.sp_releaseapplock @Resource = N'SendPriorityStatusOutbox', @LockOwner = 'Session';
        THROW;
    END CATCH
END
GO
