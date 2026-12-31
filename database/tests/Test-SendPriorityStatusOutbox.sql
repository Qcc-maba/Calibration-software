/*
    Tests for dbo.SendPriorityStatusOutbox                                                 MBA-911
    ---------------------------------------------------------------------------------------------
    LOCAL COPIES ONLY. The sender writes into the Priority server behind dbo.PriorityLinkedServer,
    and cannot run inside a transaction, so this file cannot roll its work back. It refuses to run
    unless that link loops back to this same instance (data_source localhost), where stub copies of
    Priority's load tables stand in: priority_kyul.dbo.MBA_CALIBLOAD_INIT (with its SDATE trigger),
    priority_kyul.dbo.MBA_CALIBLOAD and amaba.dbo.MBA_CALIBLOAD, plus amaba's MBA_CALIBSTATSLOG /
    MBA_CALIBSTATUSES, SERVCALLS / CALLSTATUSES (status 1 live, 2 cancelled), MBA_DOCUMENTS and
    MBA_CALIBLOADLOG. It stands in for Priority's jobs and loader by copying the rows along the
    chain itself, the way the UpdateDocPriority and to_priority_MBA_CALIBLOAD jobs do.

    It sets device A's status to "met the standard" while it runs, and puts the old status back.

    dbo.fnPriorityLinkRefusal allows only priority-test's address outside PROD, so while it runs this
    file adds 'localhost' to that function's test list, and takes it out again at the end. A run that
    died half way is undone by the next one before it starts.

    It deletes what it created at the end, and puts the mode switch and the function back. Anything
    other than 'PASS' in Result is a failure.

    What it proves:
      1. Dry run writes nothing, in Priority or here.
      2. Each pending step becomes one MBA_CALIBLOAD_INIT row, under this database's computer name and
         its OutboxId, with the user's Hebrew name, Priority's minute dates and the lab's
         next-calibration placeholder on AC. The calibration conclusion goes with GR and H1 only.
         A second run sends nothing again.
      3. Priority's answers come back: 20 -> Loaded, 30 -> Rejected with the loader's reason; a Doc
         with a rejection is held.
      4. A row already on the Priority server (a run that died before marking it) is marked, not
         written twice.
      5. A Doc MABA 2000 started on since is refused at send time, and nothing is written - also when
         MABA 2000 works on a replacement service call with the same MABA number (MBA-1073).
      6. A row that cannot be written as it is stops its Doc: the later steps wait.
      7. Answers are still collected after the switch goes back to ReportOnly; nothing is sent.
      8. Inside a transaction it refuses (51030).
      9. A rejected row Priority's loader loads on a retry turns Loaded.
     10. A calibration whose next step cannot be written stays out of the batch, so it cannot starve
         a row waiting for a retry; it comes back by itself once its data is fixed.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(14), Test NVARCHAR(80),
                    Expected NVARCHAR(80), Actual NVARCHAR(200), Result NVARCHAR(10));

DECLARE @LinkName SYSNAME = (SELECT LinkedServer FROM dbo.PriorityLinkedServer WHERE Id = 1),
        @LinkSource NVARCHAR(4000);
SELECT @LinkSource = data_source FROM sys.servers WHERE name = @LinkName;

IF ISNULL(@LinkSource, N'') NOT IN (N'localhost', N'(local)', N'.', N'127.0.0.1')
   OR DB_NAME() IN (N'Calibrator', N'CalibratorProd')
BEGIN
    SELECT Section = N'setup', Test = N'runs on a local copy only', Expected = N'link to localhost',
           Actual = CONCAT(DB_NAME(), N' via ', @LinkName, N' -> ', @LinkSource), Result = N'FAIL';
    RETURN;
END

/* Let the local loopback link through dbo.fnPriorityLinkRefusal for the length of this file. */
DECLARE @FnPlain   NVARCHAR(200) = N'VALUES (N''31.168.173.93,14330'');',
        @FnPatched NVARCHAR(200) = N'VALUES (N''31.168.173.93,14330''), (N''localhost''); /* Test-SendPriorityStatusOutbox, local only */';
DECLARE @FnOriginal NVARCHAR(MAX) = REPLACE(OBJECT_DEFINITION(OBJECT_ID(N'dbo.fnPriorityLinkRefusal')), @FnPatched, @FnPlain);
IF CHARINDEX(@FnPlain, ISNULL(@FnOriginal, N'')) = 0
BEGIN
    SELECT Section = N'setup', Test = N'dbo.fnPriorityLinkRefusal can be widened for the test',
           Expected = N'its test list', Actual = N'test list not found', Result = N'FAIL';
    RETURN;
END
/* SQL Server stores "CREATE OR ALTER" as plain CREATE, so turn that CREATE into ALTER to rerun it. */
DECLARE @FnAt INT = CHARINDEX(N'FUNCTION dbo.fnPriorityLinkRefusal (', @FnOriginal);
DECLARE @FnHead NVARCHAR(MAX) = RTRIM(LEFT(@FnOriginal, @FnAt - 1));
IF RIGHT(@FnHead, 6) <> N'CREATE'
BEGIN
    SELECT Section = N'setup', Test = N'dbo.fnPriorityLinkRefusal can be widened for the test',
           Expected = N'CREATE FUNCTION', Actual = RIGHT(@FnHead, 30), Result = N'FAIL';
    RETURN;
END
SET @FnOriginal = LEFT(@FnHead, LEN(@FnHead) - 6) + N'ALTER ' + SUBSTRING(@FnOriginal, @FnAt, LEN(@FnOriginal));
DECLARE @FnTest NVARCHAR(MAX) = REPLACE(@FnOriginal, @FnPlain, @FnPatched);
EXEC sys.sp_executesql @FnTest;

DECLARE @Computer VARCHAR(50) = 'CalibratorApp-' + DB_NAME(),
        @ModeBefore VARCHAR(12) = (SELECT Mode FROM dbo.PriorityStatusWriteMode WHERE Id = 1),
        @U1 INT, @UserName NVARCHAR(20),
        @A INT, @B INT, @C INT, @D INT, @E INT, @DocA INT, @DocB INT, @DocC INT, @DocD INT, @DocE INT,
        @MbaE NVARCHAR(100), @AStatusBefore INT,
        @ReplacementDoc INT = 2000000000,   /* a DOC no real service call has */
        @Before INT, @After INT;

/* A user with a Hebrew name, so the conversion into the Hebrew_BIN column is tested. */
SELECT TOP (1) @U1 = ID, @UserName = LEFT(LTRIM(RTRIM(CONCAT(FirstName, N' ', LastName))), 20)
FROM dbo.Users
WHERE FirstName LIKE N'%[' + NCHAR(1488) + N'-' + NCHAR(1514) + N']%'      /* Hebrew letters, alef to tav */
  AND LastName  LIKE N'%[' + NCHAR(1488) + N'-' + NCHAR(1514) + N']%'
ORDER BY ID;

/* Five received, not yet calibrated Docs with a MABA number, one device row each. */
DECLARE @Docs TABLE (n INT IDENTITY, Item INT, Doc INT);
INSERT INTO @Docs (Item, Doc)
SELECT TOP (5) i.OrderDetailsItemId, i.Doc
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.Doc IS NOT NULL AND NULLIF(i.MbaReportNumber, N'') IS NOT NULL
  AND LEN(i.MbaReportNumber) <= 20
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems x WHERE x.Doc = i.Doc AND x.IsDeleted = 0) = 1
  AND EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g WHERE g.Doc = i.Doc)
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityCalibrationStatusLog g
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = g.StatusCode
                  WHERE g.Doc = i.Doc AND (c.WrittenBy <> 'Priority' OR g.StatusCode = 'TX'))
  AND NOT EXISTS (SELECT 1 FROM amaba.dbo.MBA_CALIBSTATSLOG l
                  JOIN amaba.dbo.MBA_CALIBSTATUSES s ON s.CALIBSTATUSES = l.CALIBSTATUSES
                  JOIN dbo.PriorityCalibrationStatusCodes c ON c.StatusCode = s.STATCODE COLLATE DATABASE_DEFAULT
                  WHERE l.DOC = i.Doc AND c.WrittenBy <> 'Priority')
  AND NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusOutbox o WHERE o.Doc = i.Doc)
ORDER BY i.OrderDetailsItemId DESC;

SELECT @A = Item, @DocA = Doc FROM @Docs WHERE n = 1;
SELECT @B = Item, @DocB = Doc FROM @Docs WHERE n = 2;
SELECT @C = Item, @DocC = Doc FROM @Docs WHERE n = 3;
SELECT @D = Item, @DocD = Doc FROM @Docs WHERE n = 4;
SELECT @E = Item, @DocE = Doc FROM @Docs WHERE n = 5;
SELECT @MbaE = MbaReportNumber FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @E;
SELECT @AStatusBefore = CalibrationStatusId FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @A;

IF @E IS NULL OR @U1 IS NULL
BEGIN
    EXEC sys.sp_executesql @FnOriginal;
    SELECT Section = N'setup', Test = N'five received Docs and a user with a Hebrew name', Expected = N'found',
           Actual = N'none', Result = N'SKIP';
    RETURN;
END

DECLARE @R TABLE (OutboxId INT, Doc INT, StatusCode CHAR(2), State VARCHAR(12), Reason VARCHAR(40), IsDuplicate BIT);

UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Send' WHERE Id = 1;

BEGIN TRY
    /* ---- setup: A gets a full first report; B, C, D, E an opening -------------------------------- */
    /* A met the standard (the summary screen's verdict, by status name): its GR carries 99. */
    UPDATE dbo.OrderDetailsItems
    SET CalibrationStatusId = (SELECT StatusId FROM dbo.Statuses WHERE StatusDescriptionENG = 'TestedMetTheStandard'),
        CalibrationConclusion = NULL   /* MBA-1074: a saved verdict would win over the status */
    WHERE OrderDetailsItemId = @A;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @A, @StatusCode = 'AC', @EventKey = N'ts:ac', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @A, @StatusCode = 'GR', @EventKey = N'ts:r1', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @A, @StatusCode = 'CD', @EventKey = N'ts:r1', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @A, @StatusCode = 'H1', @EventKey = N'ts:s1', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @B, @StatusCode = 'AC', @EventKey = N'ts:ac', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @C, @StatusCode = 'AC', @EventKey = N'ts:ac', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @D, @StatusCode = 'AC', @EventKey = N'ts:ac', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @D, @StatusCode = 'GR', @EventKey = N'ts:r1', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @D, @StatusCode = 'H1', @EventKey = N'ts:s1', @UserId = @U1;
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @E, @StatusCode = 'AC', @EventKey = N'ts:ac', @UserId = @U1;

    INSERT @Out SELECT N'setup', N'ten steps recorded in Send mode', N'10 x Pending',
           CONCAT(SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END), N' x Pending'),
           IIF(SUM(CASE WHEN State = 'Pending' THEN 1 ELSE 0 END) = 10, N'PASS', N'FAIL') FROM @R;

    /* E: Priority cancelled E's service call and opened a replacement with the same MABA number;
       MABA 2000 works on the replacement (MBA-1073). E's own log stays clean. */
    INSERT INTO amaba.dbo.SERVCALLS (DOC, CALLSTATUS) VALUES (@DocE, 2), (@ReplacementDoc, 1);
    INSERT INTO amaba.dbo.MBA_DOCUMENTS (DOC, MBANUM) VALUES (@ReplacementDoc, @MbaE);
    INSERT INTO amaba.dbo.MBA_CALIBSTATSLOG (CALIBSTATSLOG, DOC, KLINE, CALIBSTATUSES, CDATE, UDATE, CALIB_USERNAME, MBA_UPDTRPORTNUM)
    SELECT (SELECT ISNULL(MAX(CALIBSTATSLOG), 0) + 1 FROM amaba.dbo.MBA_CALIBSTATSLOG),
           @ReplacementDoc, 99998, s.CALIBSTATUSES, 1, 1, N'', ''
    FROM amaba.dbo.MBA_CALIBSTATUSES AS s WHERE s.STATCODE = 'GR';

    /* B: already on the Priority server (a run that wrote it and died before marking it). */
    INSERT INTO priority_kyul.dbo.MBA_CALIBLOAD_INIT
        (CALIBLOAD, MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, UDATE, FDATE, LSTATCODE, COMPUTER_NAME)
    SELECT o.OutboxId, 'x', o.Doc, '', '', 'AC', 1, 1, 0, '', @Computer
    FROM dbo.PriorityStatusOutbox AS o WHERE o.Doc = @DocB;
    /* ... and Priority's jobs already loaded that AC into its log: it is the app's own, not MABA 2000's. */
    INSERT INTO amaba.dbo.MBA_CALIBSTATSLOG (CALIBSTATSLOG, DOC, KLINE, CALIBSTATUSES, CDATE, UDATE, CALIB_USERNAME, MBA_UPDTRPORTNUM)
    SELECT (SELECT ISNULL(MAX(CALIBSTATSLOG), 0) + 1 FROM amaba.dbo.MBA_CALIBSTATSLOG),
           @DocB, 99997, s.CALIBSTATUSES, 1, 1, N'', ''
    FROM amaba.dbo.MBA_CALIBSTATUSES AS s WHERE s.STATCODE = 'AC';

    /* A's CD was recorded with a blank MABA number; the device row has one now. */
    UPDATE dbo.PriorityStatusOutbox SET MbaReportNumber = N'' WHERE Doc = @DocA AND StatusCode = 'CD';

    /* C: MABA 2000 starts on it after the app recorded its AC. */
    INSERT INTO amaba.dbo.MBA_CALIBSTATSLOG (CALIBSTATSLOG, DOC, KLINE, CALIBSTATUSES, CDATE, UDATE, CALIB_USERNAME, MBA_UPDTRPORTNUM)
    SELECT (SELECT ISNULL(MAX(CALIBSTATSLOG), 0) + 1 FROM amaba.dbo.MBA_CALIBSTATSLOG),
           @DocC, 99999, s.CALIBSTATUSES, 1, 1, N'', ''
    FROM amaba.dbo.MBA_CALIBSTATUSES AS s WHERE s.STATCODE = 'GR';

    /* D: its GR cannot be written as it is; its H1 must wait. */
    UPDATE dbo.PriorityStatusOutbox SET MbaReportNumber = REPLICATE(N'9', 21) WHERE Doc = @DocD AND StatusCode = 'GR';

    /* ---- 1. dry run ------------------------------------------------------------------------------ */
    SELECT @Before = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    /* Called directly, never through INSERT ... EXEC: that opens a transaction, which it refuses. */
    EXEC dbo.SendPriorityStatusOutbox @Apply = 0, @ShowRows = 0;
    SELECT @After = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    INSERT @Out SELECT N'1 dry run', N'writes nothing, here or in Priority', N'0 new rows, 10 still Pending',
           CONCAT(@After - @Before, N' new rows, ', COUNT(*), N' still Pending'),
           IIF(@After = @Before AND COUNT(*) = 10 AND MAX(SendError) IS NULL, N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc IN (@DocA, @DocB, @DocC, @DocD, @DocE) AND State = 'Pending';

    /* ---- 2. send ---------------------------------------------------------------------------------- */
    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    SELECT @After = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    INSERT @Out SELECT N'2 send', N'written: A''s four steps and D''s AC', N'5 new rows, 6 Sent',
           CONCAT(@After - @Before, N' new rows, ', COUNT(*), N' Sent'),
           IIF(@After - @Before = 5 AND COUNT(*) = 6, N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc IN (@DocA, @DocB, @DocC, @DocD, @DocE) AND State = 'Sent';

    INSERT @Out SELECT N'2 send', N'A: one Priority row per step, keyed by OutboxId', N'4 rows, AC GR CD H1',
           CONCAT(COUNT(*), N' rows, ', STRING_AGG(CAST(i.STATCODE AS NVARCHAR(2)) COLLATE DATABASE_DEFAULT, N' ') WITHIN GROUP (ORDER BY i.KLINE)),
           IIF(COUNT(*) = 4 AND STRING_AGG(CAST(i.STATCODE AS NVARCHAR(2)) COLLATE DATABASE_DEFAULT, N' ') WITHIN GROUP (ORDER BY i.KLINE) = N'AC GR CD H1', N'PASS', N'FAIL')
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i
    JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = i.CALIBLOAD AND o.Doc = i.DOC
    WHERE i.COMPUTER_NAME = @Computer AND i.DOC = @DocA;

    INSERT @Out SELECT TOP 1 N'2 send', N'the user''s Hebrew name arrives intact', @UserName,
           CAST(i.USERLOGIN AS NVARCHAR(20)) COLLATE DATABASE_DEFAULT,
           IIF(CAST(i.USERLOGIN AS NVARCHAR(20)) COLLATE DATABASE_DEFAULT = @UserName
               AND CAST(i.AUTHNAME AS NVARCHAR(20)) COLLATE DATABASE_DEFAULT = @UserName, N'PASS', N'FAIL')
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i WHERE i.COMPUTER_NAME = @Computer AND i.DOC = @DocA AND i.STATCODE = 'H1';

    /* MBA-1020: EventAt is UTC; Priority gets local minutes (dbo.fnUtcToPriorityMinutes) */
    INSERT @Out SELECT TOP 1 N'2 send', N'AC: Priority local minutes, next calibration +732 days', N'CDATE = EventAt, +1054080',
           CONCAT(i.CDATE - dbo.fnUtcToPriorityMinutes(o.EventAt), N' off, +', i.NEXTCALIBDATE - i.CDATE),
           IIF(i.CDATE = dbo.fnUtcToPriorityMinutes(o.EventAt) AND i.NEXTCALIBDATE - i.CDATE = 732 * 1440
               AND i.SDATE IS NOT NULL AND CAST(i.MBANUM AS NVARCHAR(20)) COLLATE DATABASE_DEFAULT = o.MbaReportNumber, N'PASS', N'FAIL')
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i JOIN dbo.PriorityStatusOutbox AS o ON o.OutboxId = i.CALIBLOAD
    WHERE i.COMPUTER_NAME = @Computer AND i.DOC = @DocA AND i.STATCODE = 'AC';

    INSERT @Out SELECT N'2 send', N'A: the conclusion goes with GR and H1 only', N'AC- GR99 CD- H199',
           STRING_AGG(CONCAT(CAST(i.STATCODE AS NVARCHAR(2)) COLLATE DATABASE_DEFAULT,
                             ISNULL(NULLIF(CAST(i.MBA_STATUSNAME AS NVARCHAR(16)) COLLATE DATABASE_DEFAULT, N''), N'-')), N' ')
               WITHIN GROUP (ORDER BY i.KLINE),
           IIF(STRING_AGG(CONCAT(CAST(i.STATCODE AS NVARCHAR(2)) COLLATE DATABASE_DEFAULT,
                                 ISNULL(NULLIF(CAST(i.MBA_STATUSNAME AS NVARCHAR(16)) COLLATE DATABASE_DEFAULT, N''), N'-')), N' ')
                   WITHIN GROUP (ORDER BY i.KLINE) = N'AC- GR99 CD- H199', N'PASS', N'FAIL')
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i WHERE i.COMPUTER_NAME = @Computer AND i.DOC = @DocA;

    INSERT @Out SELECT N'5 ownership', N'E: MABA 2000 on the replacement call (same MABA number): refused', N'Refused OwnedByMABA2000, 0 rows',
           CONCAT(MAX(State), N' ', MAX(Reason), N', ',
                  (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocE), N' rows'),
           IIF(MAX(State) = 'Refused' AND MAX(Reason) = 'OwnedByMABA2000'
               AND (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocE) = 0,
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocE;

    INSERT @Out SELECT N'4 already', N'B, AC already in Priority''s log: Sent, not refused, not rewritten', N'1 row, Sent',
           CONCAT((SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocB), N' row, ', MAX(State)),
           IIF((SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocB) = 1
               AND MAX(State) = 'Sent', N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocB;

    INSERT @Out SELECT N'5 ownership', N'C: refused at send time, nothing written', N'Refused OwnedByMABA2000, 0 rows',
           CONCAT(MAX(State), N' ', MAX(Reason), N', ',
                  (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocC), N' rows'),
           IIF(MAX(State) = 'Refused' AND MAX(Reason) = 'OwnedByMABA2000'
               AND (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocC) = 0,
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocC;

    INSERT @Out SELECT N'6 stops', N'D: AC sent, GR in error, H1 waits', N'AC Sent, GR Pending error, H1 Pending waits',
           STRING_AGG(CONCAT(StatusCode, N' ', State, N' ', LEFT(SendError, 22)), N' | ') WITHIN GROUP (ORDER BY OutboxId),
           IIF(SUM(CASE WHEN StatusCode = 'AC' AND State = 'Sent' THEN 1 ELSE 0 END) = 1
               AND SUM(CASE WHEN StatusCode = 'GR' AND State = 'Pending' AND SendError LIKE N'MbaNumberTooLong%' THEN 1 ELSE 0 END) = 1
               AND SUM(CASE WHEN StatusCode = 'H1' AND State = 'Pending' AND SendError LIKE N'WaitsForEarlierStep%' THEN 1 ELSE 0 END) = 1,
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocD;

    SELECT @Before = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    SELECT @After = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    INSERT @Out VALUES (N'2 send', N'a second run sends nothing again', N'0 new rows',
                        CONCAT(@After - @Before, N' new rows'), IIF(@After = @Before, N'PASS', N'FAIL'));

    /* ---- 3. Priority's answer: copy along the chain as its jobs do, then answer 20 / 30 ------------ */
    INSERT INTO priority_kyul.dbo.MBA_CALIBLOAD
        (MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, UDATE, FDATE, LSTATCODE, KLINE,
         MBA_UPDTRPORTNUM, NEXTCALIBDATE, PARTMODEL, MNFCTRNAME, MNFCTRCODE)
    SELECT MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, 0, 0, LSTATCODE, KLINE,
           COALESCE(UPDATEMABANUM, ''), NEXTCALIBDATE, PARTMODEL, MNFCTRNAME, MNFCTRCODE
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocA;

    INSERT INTO amaba.dbo.MBA_CALIBLOAD
        (EXTKEY, MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, UDATE, FDATE, LSTATCODE, MBA_UPDTRPORTNUM, MBA_NEXTCALIBDATE)
    SELECT k.CALIBLOAD, k.MBANUM, k.DOC, k.MBA_STATUSNAME, k.USERLOGIN, k.STATCODE, k.CDATE, 0, 0,
           CASE WHEN k.STATCODE = 'H1' THEN '30' ELSE '20' END, k.MBA_UPDTRPORTNUM, k.NEXTCALIBDATE
    FROM priority_kyul.dbo.MBA_CALIBLOAD AS k WHERE k.DOC = @DocA;

    /* The loader logs why it refused the H1, keyed by the priority_kyul load id. */
    INSERT INTO amaba.dbo.MBA_CALIBLOADLOG (FKLINE, EXTKEY, MBANUM, FDATE, ERRDES)
    /* Priority reverses the whole message but keeps Latin runs in order, so a Latin-only reason is
       stored as it reads. The Hebrew case was checked on priority-test's own log. */
    SELECT 1, k.CALIBLOAD, k.MBANUM, 0, 'test reason' FROM priority_kyul.dbo.MBA_CALIBLOAD AS k
    WHERE k.DOC = @DocA AND k.STATCODE = 'H1';

    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @A, @StatusCode = 'H2', @EventKey = N'ts:s2', @UserId = @U1;

    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    INSERT @Out SELECT N'3 answers', N'A: three loaded, H1 rejected', N'AC Loaded GR Loaded CD Loaded H1 Rejected',
           STRING_AGG(CONCAT(StatusCode, N' ', State), N' ') WITHIN GROUP (ORDER BY OutboxId),
           IIF(STRING_AGG(CONCAT(StatusCode, N' ', State), N' ') WITHIN GROUP (ORDER BY OutboxId) = N'AC Loaded GR Loaded CD Loaded H1 Rejected',
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocA AND StatusCode <> 'H2';

    INSERT @Out SELECT N'3 answers', N'A: the H2 after a rejection is held', N'Pending HeldAfterRejection, not written',
           CONCAT(MAX(o.State), N' ', LEFT(MAX(o.SendError), 20), N', ',
                  (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocA AND STATCODE = 'H2'), N' rows'),
           IIF(MAX(o.State) = 'Pending' AND MAX(o.SendError) LIKE N'HeldAfterRejection%'
               AND (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocA AND STATCODE = 'H2') = 0,
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox AS o WHERE o.Doc = @DocA AND o.StatusCode = 'H2';

    INSERT @Out SELECT N'3 answers', N'A: the Priority row ids are kept', N'4 with InitKline and LoadId',
           CONCAT(SUM(CASE WHEN PriorityInitKline IS NOT NULL AND PriorityLoadId IS NOT NULL THEN 1 ELSE 0 END), N' with both'),
           IIF(SUM(CASE WHEN PriorityInitKline IS NOT NULL AND PriorityLoadId IS NOT NULL THEN 1 ELSE 0 END) = 4, N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocA AND State IN ('Loaded', 'Rejected');

    INSERT @Out SELECT N'3 answers', N'A: the H1 keeps Priority''s reason', N'RejectedByPriority: test reason',
           ISNULL(MAX(SendError), N'(none)'), IIF(MAX(SendError) = N'RejectedByPriority: test reason', N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocA AND StatusCode = 'H1';

    /* ---- 7. back to ReportOnly: answers still come in, nothing is sent ---------------------------- */
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;
    UPDATE dbo.PriorityStatusOutbox SET MbaReportNumber = NULL WHERE Doc = @DocD AND StatusCode = 'GR';   /* would now go */
    INSERT INTO priority_kyul.dbo.MBA_CALIBLOAD
        (MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, UDATE, FDATE, LSTATCODE, KLINE,
         MBA_UPDTRPORTNUM, NEXTCALIBDATE, PARTMODEL, MNFCTRNAME, MNFCTRCODE)
    SELECT MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, 0, 0, LSTATCODE, KLINE, '', NEXTCALIBDATE, '', '', ''
    FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC = @DocB;
    INSERT INTO amaba.dbo.MBA_CALIBLOAD
        (EXTKEY, MBANUM, DOC, MBA_STATUSNAME, USERLOGIN, STATCODE, CDATE, UDATE, FDATE, LSTATCODE, MBA_UPDTRPORTNUM, MBA_NEXTCALIBDATE)
    SELECT k.CALIBLOAD, k.MBANUM, k.DOC, '', '', k.STATCODE, k.CDATE, 0, 0, '20', '', 0
    FROM priority_kyul.dbo.MBA_CALIBLOAD AS k WHERE k.DOC = @DocB;

    SELECT @Before = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    SELECT @After = COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer;
    INSERT @Out SELECT N'7 report only', N'B''s answer collected, D''s GR not sent', N'B Loaded, 0 new rows',
           CONCAT(N'B ', MAX(State), N', ', @After - @Before, N' new rows'),
           IIF(MAX(State) = 'Loaded' AND @After = @Before, N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocB;

    /* ---- 9. Priority's retry: its loader retries a refused row for 72 hours ------------------------ */
    UPDATE a SET LSTATCODE = '20'
    FROM amaba.dbo.MBA_CALIBLOAD AS a
    JOIN priority_kyul.dbo.MBA_CALIBLOAD AS k ON k.CALIBLOAD = a.EXTKEY
    WHERE k.DOC = @DocA AND k.STATCODE = 'H1';
    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    INSERT @Out SELECT N'9 retry', N'A: the H1 Priority loaded on a retry turns Loaded', N'Loaded, no error',
           CONCAT(MAX(State), N', ', ISNULL(MAX(SendError), N'no error')),
           IIF(MAX(State) = 'Loaded' AND MAX(SendError) IS NULL, N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocA AND StatusCode = 'H1';

    /* ---- 10. stuck rows cannot starve a retry ----------------------------------------------------- */
    /* D's GR cannot be written again (its number too long): D is blocked. B's next step failed once
       in a link outage, and A's H2 waited while A was held. With a batch of two, the old order
       picked D's GR and H1 (the lowest ids) every run, forever, and sent nothing. */
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'Send' WHERE Id = 1;
    UPDATE dbo.PriorityStatusOutbox SET MbaReportNumber = REPLICATE(N'9', 21) WHERE Doc = @DocD AND StatusCode = 'GR';
    INSERT @R EXEC dbo.RecordPriorityStatusEvent @OrderDetailsItemId = @B, @StatusCode = 'GR', @EventKey = N'ts:r1', @UserId = @U1;
    UPDATE dbo.PriorityStatusOutbox SET SendError = N'SendFailed: test outage', SendAttempts = 1
    WHERE Doc = @DocB AND StatusCode = 'GR' AND State = 'Pending';

    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @BatchSize = 2, @ShowRows = 0;
    INSERT @Out SELECT N'10 queue', N'batch of 2: the retries go, blocked D stays out', N'B GR Sent | D GR, H1 Pending',
           CONCAT(N'B GR ', (SELECT MAX(State) FROM dbo.PriorityStatusOutbox WHERE Doc = @DocB AND StatusCode = 'GR'),
                  N' | D ', STRING_AGG(CONCAT(StatusCode, N' ', State, N' ', LEFT(SendError, 16)), N', ') WITHIN GROUP (ORDER BY OutboxId)),
           IIF((SELECT MAX(State) FROM dbo.PriorityStatusOutbox WHERE Doc = @DocB AND StatusCode = 'GR') = 'Sent'
               AND SUM(CASE WHEN StatusCode = 'GR' AND State = 'Pending' AND SendError LIKE N'MbaNumberTooLong%' THEN 1 ELSE 0 END) = 1
               AND SUM(CASE WHEN StatusCode = 'H1' AND State = 'Pending' AND SendError LIKE N'WaitsForEarlierStep%' THEN 1 ELSE 0 END) = 1,
               N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocD AND StatusCode IN ('GR', 'H1');

    /* D's number is fixed on the device row: D comes back by itself. */
    UPDATE dbo.PriorityStatusOutbox SET MbaReportNumber = NULL WHERE Doc = @DocD AND StatusCode = 'GR';
    EXEC dbo.SendPriorityStatusOutbox @Apply = 1, @ShowRows = 0;
    INSERT @Out SELECT N'10 queue', N'D''s number fixed: its GR and H1 go, in order', N'GR Sent, H1 Sent',
           STRING_AGG(CONCAT(StatusCode, N' ', State), N', ') WITHIN GROUP (ORDER BY OutboxId),
           IIF(STRING_AGG(CONCAT(StatusCode, N' ', State), N', ') WITHIN GROUP (ORDER BY OutboxId) = N'GR Sent, H1 Sent', N'PASS', N'FAIL')
    FROM dbo.PriorityStatusOutbox WHERE Doc = @DocD AND StatusCode IN ('GR', 'H1');
    UPDATE dbo.PriorityStatusWriteMode SET Mode = 'ReportOnly' WHERE Id = 1;

    /* ---- 8. a batch too big for OPENQUERY's 8 KB ----------------------------------------------------- */
    BEGIN TRY
        EXEC dbo.SendPriorityStatusOutbox @Apply = 0, @BatchSize = 201, @ShowRows = 0;
        INSERT @Out VALUES (N'8 errors', N'a batch over 200 is refused', N'error 51031', N'no error', N'FAIL');
    END TRY
    BEGIN CATCH
        INSERT @Out VALUES (N'8 errors', N'a batch over 200 is refused', N'error 51031',
                            CONCAT(N'error ', ERROR_NUMBER()), IIF(ERROR_NUMBER() = 51031, N'PASS', N'FAIL'));
    END CATCH

    /* ---- 8. never inside a transaction ------------------------------------------------------------ */
    BEGIN TRY
        BEGIN TRAN;
        EXEC dbo.SendPriorityStatusOutbox @Apply = 0;
        ROLLBACK;
        INSERT @Out VALUES (N'8 errors', N'inside a transaction it refuses', N'error 51030', N'no error', N'FAIL');
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        INSERT @Out VALUES (N'8 errors', N'inside a transaction it refuses', N'error 51030',
                            CONCAT(N'error ', ERROR_NUMBER()), IIF(ERROR_NUMBER() = 51030, N'PASS', N'FAIL'));
    END CATCH
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    INSERT @Out VALUES (N'error', N'the test stopped', N'no error', ERROR_MESSAGE(), N'FAIL');
END CATCH

/* ---- clean up everything this file created ---------------------------------------------------------- */
DELETE g FROM amaba.dbo.MBA_CALIBLOADLOG AS g
WHERE g.EXTKEY IN (SELECT k.CALIBLOAD FROM priority_kyul.dbo.MBA_CALIBLOAD AS k
                   JOIN priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i ON i.KLINE = k.KLINE
                   WHERE i.COMPUTER_NAME = @Computer AND i.DOC IN (@DocA, @DocB, @DocC, @DocD, @DocE));
DELETE FROM amaba.dbo.SERVCALLS WHERE DOC IN (@DocE, @ReplacementDoc);
DELETE FROM amaba.dbo.MBA_DOCUMENTS WHERE DOC = @ReplacementDoc;
DELETE FROM amaba.dbo.MBA_CALIBSTATSLOG WHERE DOC = @ReplacementDoc AND KLINE = 99998;
UPDATE dbo.OrderDetailsItems SET CalibrationStatusId = @AStatusBefore WHERE OrderDetailsItemId = @A;
DELETE a FROM amaba.dbo.MBA_CALIBLOAD AS a
WHERE a.EXTKEY IN (SELECT k.CALIBLOAD FROM priority_kyul.dbo.MBA_CALIBLOAD AS k
                   JOIN priority_kyul.dbo.MBA_CALIBLOAD_INIT AS i ON i.KLINE = k.KLINE
                   WHERE i.COMPUTER_NAME = @Computer AND i.DOC IN (@DocA, @DocB, @DocC, @DocD, @DocE));
DELETE k FROM priority_kyul.dbo.MBA_CALIBLOAD AS k
WHERE k.KLINE IN (SELECT KLINE FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT
                  WHERE COMPUTER_NAME = @Computer AND DOC IN (@DocA, @DocB, @DocC, @DocD, @DocE));
DELETE FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC IN (@DocA, @DocB, @DocC, @DocD, @DocE);
DELETE FROM amaba.dbo.MBA_CALIBSTATSLOG WHERE DOC = @DocC AND KLINE = 99999;
DELETE FROM amaba.dbo.MBA_CALIBSTATSLOG WHERE DOC = @DocB AND KLINE = 99997;
DELETE FROM dbo.PriorityStatusOutbox WHERE Doc IN (@DocA, @DocB, @DocC, @DocD, @DocE);
UPDATE dbo.PriorityStatusWriteMode SET Mode = @ModeBefore WHERE Id = 1;
EXEC sys.sp_executesql @FnOriginal;

INSERT @Out SELECT N'clean up', N'link check back as it was', N'localhost refused',
       ISNULL(dbo.fnPriorityLinkRefusal(@LinkName), N'(allowed)'),
       IIF(dbo.fnPriorityLinkRefusal(@LinkName) IS NOT NULL
           AND CHARINDEX(@FnPatched, OBJECT_DEFINITION(OBJECT_ID(N'dbo.fnPriorityLinkRefusal'))) = 0, N'PASS', N'FAIL');

INSERT @Out SELECT N'clean up', N'nothing left behind', N'0 rows, mode restored',
       CONCAT((SELECT COUNT(*) FROM dbo.PriorityStatusOutbox WHERE Doc IN (@DocA, @DocB, @DocC, @DocD, @DocE))
            + (SELECT COUNT(*) FROM priority_kyul.dbo.MBA_CALIBLOAD_INIT WHERE COMPUTER_NAME = @Computer AND DOC IN (@DocA, @DocB, @DocC, @DocD, @DocE)),
              N' rows, mode ', (SELECT Mode FROM dbo.PriorityStatusWriteMode WHERE Id = 1)),
       IIF((SELECT COUNT(*) FROM dbo.PriorityStatusOutbox WHERE Doc IN (@DocA, @DocB, @DocC, @DocD, @DocE)) = 0
           AND (SELECT Mode FROM dbo.PriorityStatusWriteMode WHERE Id = 1) = @ModeBefore, N'PASS', N'FAIL');

SELECT Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;
SELECT SUM(CASE WHEN Result = N'PASS' THEN 1 ELSE 0 END) AS Passed,
       SUM(CASE WHEN Result = N'FAIL' THEN 1 ELSE 0 END) AS Failed,
       SUM(CASE WHEN Result = N'SKIP' THEN 1 ELSE 0 END) AS Skipped
FROM @Out;
