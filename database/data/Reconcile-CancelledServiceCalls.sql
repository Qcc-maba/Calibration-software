/*
    Reconcile-CancelledServiceCalls                                                     MBA-1073
    ---------------------------------------------------------------------------------------------
    One-off clean-up of the device rows that point at a cancelled Priority service call, run
    through the procedure the hourly import now calls (dbo.ReconcileCancelledServiceCalls). The
    procedure is the whole fix; this file only fixes the order of work.

    Measured 2026-12-06, read-only:
      PROD   87 active rows (84 DOCs) of 11,164. 38 with a live replacement (20 by MABA number,
             18 by device + order document), 14 of them already imported as a second row;
             49 with no replacement. None with app work. Expected with the PR #93 review rules:
             15 Repoint, 14 Retire-Imported, 49 Retire-NoReplacement, 9 Review (6 OtherLine,
             3 OtherDevice).
      STAGE  32 active rows of 6,203 (against priority-test). First apply 2026-12-06: 19 repointed,
             11 retired. The review then showed 14 of those 19 had moved a row onto another
             device's call (10) or another order line (4); those 14 were restored (Doc + DOC_N,
             DOC_N from PROD's row on the same Doc) and now read Review-OtherDevice / -OtherLine.
             Rollback copy: C:\Users\skulas\dev\rollback\MBA-1073\STAGE-2026-12-06\.
             Now: 5 repointed, 11 retired, 16 Review (10 OtherDevice, 4 OtherLine, 2 AppWork).

    Deploy first, in this order, on the database being fixed (Hebrew-safe: the prod deploy script,
    Invoke-CalibratorStageSqlFile.ps1, or sqlcmd -f 65001 - never plain sqlcmd -i):
      database/procedures/dbo.PriorityCancelledServiceCalls.table.sql
      database/procedures/dbo.ReconcileCancelledServiceCallsLog.table.sql
      database/procedures/dbo.ReconcileCancelledServiceCalls.sql
    then run this file's step 1, read every row, and only then step 2.
    Deploy database/procedures/stg.MergeOrdersData.sql after step 2, so the import keeps cancelled
    calls out from then on.

    Verify: run step 1 again. Repoint, RetireImported and RetireNoReplacement must read 0, and
    CacheToAdd / CacheToRemove 0 (or the few calls Priority cancelled in the meantime). Review rows
    stay; each applied run lists them in dbo.ReconcileCancelledServiceCallsLog.ReviewRows.
*/

/* Step 1 - dry run: what would change. Writes nothing. */
EXEC dbo.ReconcileCancelledServiceCalls @Apply = 0;

/* Step 2 - apply. Uncomment only after reading step 1's result.
EXEC dbo.ReconcileCancelledServiceCalls @Apply = 1;
*/
