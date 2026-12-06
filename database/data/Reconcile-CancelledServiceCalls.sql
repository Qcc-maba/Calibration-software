/*
    Reconcile-CancelledServiceCalls                                                     MBA-1073
    ---------------------------------------------------------------------------------------------
    One-off clean-up of the device rows that point at a cancelled Priority service call, run
    through the procedure the hourly import now calls (dbo.ReconcileCancelledServiceCalls). The
    procedure is the whole fix; this file only fixes the order of work.

    Measured 2026-12-06, read-only:
      PROD   87 active rows (84 DOCs) of 11,164. 38 with a live replacement (20 by MABA number,
             18 by device + order document), 14 of them already imported as a second row;
             49 with no replacement. None with app work.
      STAGE  32 active rows of 6,203 (against priority-test): 19 Repoint, 11 Retire-Imported,
             0 Retire-NoReplacement, 2 Review-AppWork (614: user, status and calibration date;
             4259: an MBA-911 outbox row). Applied 2026-12-06: 19 repointed, 11 retired,
             4,646 cancelled calls cached; the dry run after it reports 0 / 0 / 0 and the 2 reviews.

    Deploy first, in this order, on the database being fixed:
      database/procedures/dbo.PriorityCancelledServiceCalls.table.sql
      database/procedures/dbo.ReconcileCancelledServiceCalls.sql
    then run this file's step 1, read the result, and only then step 2.
    Deploy database/procedures/stg.MergeOrdersData.sql after step 2, so the import keeps cancelled
    calls out from then on.

    Verify: run step 1 again. Repoint, RetireImported and RetireNoReplacement must read 0, and
    CacheToAdd / CacheToRemove 0 (or the few calls Priority cancelled in the meantime).
*/

/* Step 1 - dry run: what would change. Writes nothing. */
EXEC dbo.ReconcileCancelledServiceCalls @Apply = 0;

/* Step 2 - apply. Uncomment only after reading step 1's result.
EXEC dbo.ReconcileCancelledServiceCalls @Apply = 1;
*/
