/*
    Repair car-days that have no calibrator or no equipment                            MBA-1046
    ---------------------------------------------------------------------------------------------
    Why: until MBA-1046, dbo.AssignCarToOrder adopted a calibrator or equipment row only when its
    CarId and AssigmentDate were both NULL, but dbo.AssignCalibratorsToOrder writes the order's
    start date with no car. Nothing ever matched, so car-days were saved with nobody on them and
    the work diary ("כיולי חוץ" -> "יומן עבודה") did not show them. STAGE, 2026-12-03: 22 live
    car-days on active orders, 9 without a calibrator on the same car and day (LA26104798 among
    them: calibrator 2051 dated 08.11 on no car, car 5 on 11.11).

    How: for every live car-day of an active order that has no live calibrator or no live
    equipment row on that car and day, run dbo.AssignCarToOrder again with the day's existing
    time slots. Its quarters merge, so the car row keeps its slots; its back-fill (MBA-1046)
    adopts the order's rows on no car, or copies the order's earliest set from another day.
    Repairing through the procedure means the repair and every later save follow one rule.

    @Apply = 0 (default) runs everything inside a transaction, reports the result, and rolls
    back. @Apply = 1 commits. Idempotent: a second run lists only car-days with nothing to copy
    from (an order with no calibrator or no equipment anywhere), and changes nothing.

    Needs dbo.AssignCarToOrder from MBA-1046 deployed first; it refuses to run otherwise.
    @LoggedInUserEmail is recorded as UpdateUserID / CreatedByUserId on the rows written.
*/
SET NOCOUNT ON;

/* RETIRED 2026-12-15 (MBA-1046, CS PR #136). Applied on STAGE 2026-12-03 and PROD 2026-12-09. Since
   PR #136 a car-day emptied by the coordinator is kept on purpose (decision 39001), so filling every
   car-day that has nobody on it would undo that choice. Kept for history; it refuses to run. */
THROW 51000, 'Repair-CarDaysWithoutCalibrator.sql is retired (MBA-1046, 2026-12-15): emptied car-days are kept on purpose.', 1;
SET XACT_ABORT OFF;   /* the procedure sets its own XACT_ABORT */

DECLARE @Apply BIT = 0;
DECLARE @LoggedInUserEmail NVARCHAR(100) = NULL;   /* an active internal user; fill in before running */

IF NOT EXISTS (SELECT 1 FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) WHERE UserId IS NOT NULL)
    THROW 51000, 'Set @LoggedInUserEmail to an active internal user first.', 1;

IF ISNULL(OBJECT_DEFINITION(OBJECT_ID(N'dbo.AssignCarToOrder')), N'') NOT LIKE N'%MBA-1046: bring the order''s equipment and calibrators%'
    THROW 51000, 'dbo.AssignCarToOrder from MBA-1046 is not deployed here; deploy it before this repair.', 1;

DECLARE @Days TABLE (Seq INT IDENTITY PRIMARY KEY, OrderWorkPlanId INT, OrderNumber NCHAR(12), CarId INT,
                     AssignDate DATE, Quarters NVARCHAR(10),
                     CalBefore INT, EqBefore INT, CalAfter INT NULL, EqAfter INT NULL, Error NVARCHAR(400) NULL);

INSERT @Days (OrderWorkPlanId, OrderNumber, CarId, AssignDate, Quarters, CalBefore, EqBefore)
SELECT c.OrderWorkPlanId, wp.OrderNumber, c.CarId, CAST(c.AssignDate AS DATE),
       /* NULL, not '', when no slot is set: dbo.ParseCSVToTable('') returns one empty row, which
          AssignCarToOrder's INT table reads as quarter 0 and would set the 9:00 slot. */
       NULLIF(CONCAT_WS(N',', IIF(c.AssignQuater0 = 1, N'0', NULL), IIF(c.AssignQuater1 = 1, N'1', NULL),
                              IIF(c.AssignQuater2 = 1, N'2', NULL), IIF(c.AssignQuater3 = 1, N'3', NULL)), N''),
       (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan AS ca
        WHERE ca.OrderWorkPlanId = c.OrderWorkPlanId AND ca.CarId = c.CarId AND ca.AssigmentDate = c.AssignDate AND ca.IsDeleted = 0),
       (SELECT COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders AS md
        WHERE md.OrderWorkPlanId = c.OrderWorkPlanId AND md.CarId = c.CarId AND md.AssigmentDate = c.AssignDate AND md.IsDeleted = 0)
FROM dbo.CarsToOrder AS c
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = c.OrderWorkPlanId AND wp.IsCancelled = 0
WHERE c.IsDeleted = 0
ORDER BY c.OrderWorkPlanId, c.AssignDate, c.CarId;

DELETE @Days WHERE CalBefore > 0 AND EqBefore > 0;

DECLARE @Seq INT = 0, @Wp INT, @Order NCHAR(12), @Car INT, @Day DATE, @Q NVARCHAR(10);

BEGIN TRANSACTION;

WHILE 1 = 1
BEGIN
    SELECT TOP 1 @Seq = Seq, @Wp = OrderWorkPlanId, @Order = OrderNumber, @Car = CarId, @Day = AssignDate, @Q = Quarters
    FROM @Days WHERE Seq > @Seq ORDER BY Seq;
    IF @@ROWCOUNT = 0 BREAK;

    BEGIN TRY
        SAVE TRANSACTION OneDay;
        EXEC dbo.AssignCarToOrder @CarID = @Car, @OrderNumber = @Order, @Date = @Day, @QuartersOfDay = @Q, @LoggedInUserEmail = @LoggedInUserEmail;
    END TRY
    BEGIN CATCH
        /* XACT_ABORT inside the procedure dooms the whole transaction on any error: stop, report. */
        UPDATE @Days SET Error = LEFT(CONCAT(ERROR_NUMBER(), N' ', ERROR_MESSAGE()), 400) WHERE Seq = @Seq;
        BREAK;
    END CATCH;

    UPDATE d SET
        CalAfter = (SELECT COUNT(*) FROM dbo.CalibratorsToWorkPlan AS ca
                    WHERE ca.OrderWorkPlanId = @Wp AND ca.CarId = @Car AND ca.AssigmentDate = @Day AND ca.IsDeleted = 0),
        EqAfter  = (SELECT COUNT(*) FROM dbo.MeasurementDevicesToOrderHeaders AS md
                    WHERE md.OrderWorkPlanId = @Wp AND md.CarId = @Car AND md.AssigmentDate = @Day AND md.IsDeleted = 0)
    FROM @Days AS d WHERE d.Seq = @Seq;

    /* Idempotent: a car-day the procedure could add nobody to is put back exactly as it was,
       including the CarsToOrder UpdatedDate / UpdateUserID the procedure always rewrites. */
    IF EXISTS (SELECT 1 FROM @Days WHERE Seq = @Seq AND CalAfter = CalBefore AND EqAfter = EqBefore)
        ROLLBACK TRANSACTION OneDay;
END;

DECLARE @Failed BIT = IIF(EXISTS (SELECT 1 FROM @Days WHERE Error IS NOT NULL), 1, 0);

IF @@TRANCOUNT > 0
BEGIN
    IF @Apply = 1 AND @Failed = 0 COMMIT; ELSE ROLLBACK;
END;

SELECT OrderNumber, CarId, AssignDate, Quarters,
       CalBefore, CalAfter, EqBefore, EqAfter,
       CASE WHEN Error IS NOT NULL THEN N'ERROR (nothing kept): ' + Error
            WHEN CalAfter IS NULL THEN N'not reached (stopped at an error)'
            WHEN CalAfter = CalBefore AND EqAfter = EqBefore THEN N'nothing to copy from'
            ELSE CONCAT(IIF(@Apply = 1 AND @Failed = 0, N'added ', N'would add (dry run) '),
                        CalAfter - CalBefore, N' calibrator(s), ', EqAfter - EqBefore, N' device(s)') END AS Outcome
FROM @Days ORDER BY Seq;
