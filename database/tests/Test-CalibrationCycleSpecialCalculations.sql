/*
    Tests for the cycle special calculations                                               MBA-502
    ---------------------------------------------------------------------------------------------
    dbo.SaveCalibrationCycleSpecialCalculations, dbo.GetCalibrationCycleSpecialCalculations,
    dbo.MoveCalibrationCycleSpecialCalculations (through dbo.UpdateCalibrationCycle, including a move
    onto a revived cycle that still has a deleted cycle's results), the special calculations step of
    dbo.DeleteCalibrationCycle, and the MBA-1030 report lock (55001) on the save and the move.
    dbo.GetCalibrationCycleChanges is covered in Test-CalibrationCycleChanges.sql.

    Run against a database where the two tables and these procedures are deployed. Anything other
    than 'PASS' in Result is a failure. Every write happens inside a transaction that is rolled back,
    so the file leaves the database as it found it. Each refusal runs in a transaction of its own,
    because the procedures run with XACT_ABORT ON and an error dooms the transaction it happens in.
    One result set, the last row being the totals.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(12), Test NVARCHAR(100),
                    Expected NVARCHAR(300), Actual NVARCHAR(300), Result NVARCHAR(10));

DROP TABLE IF EXISTS #S;
CREATE TABLE #S (Outcome NVARCHAR(10), CalculationType NVARCHAR(30));
DROP TABLE IF EXISTS #G;
CREATE TABLE #G (CalibrationCycleSpecialCalculationId INT, OrderDetailsItemId INT, CalibrationCycleStartDate VARCHAR(24),
                 CalculationType NVARCHAR(30), RangeStart VARCHAR(24), RangeEnd VARCHAR(24),
                 ReferenceTemperature DECIMAL(18,6), ZValue DECIMAL(18,6),
                 ReferenceTemperatureChannel INT, ReferenceHumidityChannel INT, SavedAt VARCHAR(24),
                 Channel INT, F0Minutes DECIMAL(38,6), NotCalculated NVARCHAR(20), GapSeconds DECIMAL(18,3),
                 HumidityAverage DECIMAL(18,6), HumidityMin DECIMAL(18,6), HumidityMax DECIMAL(18,6));
DROP TABLE IF EXISTS #U;
CREATE TABLE #U (Action NVARCHAR(10), CycleUid UNIQUEIDENTIFIER, MovedPoints INT, MovedRemarks INT, MovedMarkers INT,
                 MovedSpecialCalculations INT);

DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email IS NOT NULL ORDER BY ID);

/* a live cycle on a line whose report is not being updated, and a start time on its line that no
   cycle uses */
DECLARE @Item INT, @Cycle DATETIME2(0), @End DATETIME2(0), @Status INT;
SELECT TOP (1) @Item = c.OrderDetailsItemId, @Cycle = c.CalibrationCycleStartDate,
       @End = c.CalibrationCycleEndDate, @Status = c.CalibrationCycleStatusId
FROM dbo.CalibrationCycles AS c
WHERE c.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS r
                  WHERE r.OrderDetailsItemId = c.OrderDetailsItemId AND r.Status = N'Open')
ORDER BY c.OrderDetailsItemId DESC, c.CalibrationCycleStartDate DESC;
DECLARE @NewCycle DATETIME2(0) = DATEADD(MINUTE, 7, @Cycle);
WHILE EXISTS (SELECT 1 FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @NewCycle)
    SET @NewCycle = DATEADD(MINUTE, 1, @NewCycle);
DECLARE @CycleText VARCHAR(24) = CONVERT(VARCHAR(23), @Cycle, 126) + 'Z',
        @NewCycleText VARCHAR(24) = CONVERT(VARCHAR(23), @NewCycle, 126) + 'Z';

DECLARE @F0 NVARCHAR(MAX) = N'{"Type":"F0","RangeStart":"2026-12-28T07:00:00.250Z","RangeEnd":"2026-12-28T07:30:00.000Z",
    "ReferenceTemperature":121.1,"ZValue":10,
    "Channels":[{"Channel":1,"F0Minutes":12.34},
                {"Channel":2,"NotCalculated":"GapTooLong","GapSeconds":95},
                {"Channel":3,"NotCalculated":"TooFewReadings"}]}';
DECLARE @Hum NVARCHAR(MAX) = N'{"Type":"HumidityDistribution","RangeStart":"2026-12-28T07:00:00Z","RangeEnd":"2026-12-28T07:30:00Z",
    "ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,
    "Channels":[{"Channel":1,"Average":45.1,"Min":44.0,"Max":46.3},{"Channel":2,"Average":47.5,"Min":46,"Max":49}]}';
DECLARE @Both NVARCHAR(MAX) = N'[' + @F0 + N',' + @Hum + N']';
DECLARE @Err NVARCHAR(400), @T NVARCHAR(200);


/* =============================================================================================
   Section 1 - save, read back, no change, replace one type, keep the other, []
   ============================================================================================= */
BEGIN TRANSACTION;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both;
    INSERT @Out SELECT N'1 save', N'dry run: 2 WouldSave, nothing written', N'2 / 0',
        CONCAT((SELECT COUNT(*) FROM #S WHERE Outcome = N'WouldSave'), N' / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle)), NULL;
    DELETE #S;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    INSERT @Out SELECT N'1 save', N'apply: 2 Saved, 2 calculations with 5 channels', N'2 / 2 / 5',
        CONCAT((SELECT COUNT(*) FROM #S WHERE Outcome = N'Saved'), N' / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle AND IsDeleted = 0), N' / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculationChannels AS c
                JOIN dbo.CalibrationCycleSpecialCalculations AS s
                  ON s.CalibrationCycleSpecialCalculationId = c.CalibrationCycleSpecialCalculationId
                WHERE s.OrderDetailsItemId = @Item AND s.CalibrationCycleStartDate = @Cycle AND s.IsDeleted = 0)), NULL;
    DELETE #S;

    INSERT #G EXEC dbo.GetCalibrationCycleSpecialCalculations @OrderDetailsItemId = @Item;
    INSERT @Out SELECT N'1 read', N'F0 comes back with its range (ms kept) and parameters',
        N'2026-12-28T07:00:00.250Z / 2026-12-28T07:30:00Z / 121.100000 / 10.000000',
        (SELECT TOP (1) CONCAT(RangeStart, N' / ', RangeEnd, N' / ', ReferenceTemperature, N' / ', ZValue) FROM #G
         WHERE CalculationType = N'F0' AND CalibrationCycleStartDate = @CycleText), NULL;
    INSERT @Out SELECT N'1 read', N'F0 channels: a value, a gap, too few readings',
        N'1:12.340000:-:- | 2:-:GapTooLong:95.000 | 3:-:TooFewReadings:-',
        (SELECT STRING_AGG(CONCAT(Channel, N':', ISNULL(CAST(F0Minutes AS NVARCHAR(40)), N'-'), N':',
                                  ISNULL(NotCalculated, N'-'), N':', ISNULL(CAST(GapSeconds AS NVARCHAR(40)), N'-')), N' | ')
                WITHIN GROUP (ORDER BY Channel)
         FROM #G WHERE CalculationType = N'F0' AND CalibrationCycleStartDate = @CycleText), NULL;
    INSERT @Out SELECT N'1 read', N'humidity: reference channels and per-channel results',
        N'3/4 | 1:45.100000/44.000000/46.300000 | 2:47.500000/46.000000/49.000000',
        (SELECT CONCAT(MAX(ReferenceTemperatureChannel), N'/', MAX(ReferenceHumidityChannel), N' | ',
                       STRING_AGG(CONCAT(Channel, N':', HumidityAverage, N'/', HumidityMin, N'/', HumidityMax), N' | ')
                           WITHIN GROUP (ORDER BY Channel))
         FROM #G WHERE CalculationType = N'HumidityDistribution' AND CalibrationCycleStartDate = @CycleText), NULL;
    DELETE #G;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    INSERT @Out SELECT N'1 save', N'the same again: 2 NoChange, no new row', N'2 / 2',
        CONCAT((SELECT COUNT(*) FROM #S WHERE Outcome = N'NoChange'), N' / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle)), NULL;
    DELETE #S;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Apply = 1,
        @Calculations = N'[{"Type":"F0","RangeStart":"2026-12-28T07:00:00Z","RangeEnd":"2026-12-28T07:40:00Z",
                            "ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":15}]}]';
    INSERT @Out SELECT N'1 save', N'a new F0 replaces the old F0 and keeps the humidity',
        N'Saved F0 / live: F0 HumidityDistribution / F0 deleted: 1',
        CONCAT((SELECT CONCAT(Outcome, N' ', CalculationType) FROM #S), N' / live: ',
               (SELECT STRING_AGG(CalculationType, N' ') WITHIN GROUP (ORDER BY CalculationType)
                FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle AND IsDeleted = 0), N' / F0 deleted: ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle AND IsDeleted = 1
                  AND CalculationType = N'F0')), NULL;
    DELETE #S;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = N'[]', @Apply = 1;
    INSERT @Out SELECT N'1 save', N'[] returns nothing and changes nothing', N'0 rows / 2 live',
        CONCAT((SELECT COUNT(*) FROM #S), N' rows / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @Cycle AND IsDeleted = 0), N' live'), NULL;
    DELETE #S;

ROLLBACK TRANSACTION;


/* =============================================================================================
   Section 2 - the cycle moves (dbo.UpdateCalibrationCycle), then is deleted
   ============================================================================================= */
BEGIN TRANSACTION;

    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    DELETE #S;

    INSERT #U EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @OriginalStartDate = @Cycle, @CalibrationCycleStartDate = @NewCycle,
        @CalibrationCycleEndDate = @End, @CalibrationCycleStatusId = @Status;
    INSERT #G EXEC dbo.GetCalibrationCycleSpecialCalculations @OrderDetailsItemId = @Item;
    INSERT @Out SELECT N'2 move', N'the move reports 2 and both calculations follow the cycle',
        N'2 / at new start: 2 / at old start: 0',
        CONCAT((SELECT MovedSpecialCalculations FROM #U), N' / at new start: ',
               (SELECT COUNT(DISTINCT CalculationType) FROM #G WHERE CalibrationCycleStartDate = @NewCycleText),
               N' / at old start: ',
               (SELECT COUNT(*) FROM #G WHERE CalibrationCycleStartDate = @CycleText)), NULL;
    DELETE #G;

    EXEC dbo.DeleteCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @NewCycle;
    INSERT #G EXEC dbo.GetCalibrationCycleSpecialCalculations @OrderDetailsItemId = @Item;
    INSERT @Out SELECT N'2 delete', N'deleting the cycle retires its calculations', N'0 returned / 0 live',
        CONCAT((SELECT COUNT(*) FROM #G WHERE CalibrationCycleStartDate = @NewCycleText), N' returned / ',
               (SELECT COUNT(*) FROM dbo.CalibrationCycleSpecialCalculations
                WHERE OrderDetailsItemId = @Item AND CalibrationCycleStartDate = @NewCycle AND IsDeleted = 0), N' live'), NULL;
    DELETE #G;

ROLLBACK TRANSACTION;


/* =============================================================================================
   Section 2b - a cycle with no calculations moves onto a revived row that still has some
   (review of #188): the leftovers are retired, not shown on the moved cycle
   ============================================================================================= */
BEGIN TRANSACTION;

    /* the cycle leaves @Cycle, whose row is now soft-deleted */
    INSERT #U EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @OriginalStartDate = @Cycle, @CalibrationCycleStartDate = @NewCycle,
        @CalibrationCycleEndDate = @End, @CalibrationCycleStatusId = @Status;
    DELETE #U;

    /* a deleted cycle's results left live at @Cycle (old data, from before DeleteCalibrationCycle retired them) */
    DECLARE @Leftover INT;
    INSERT dbo.CalibrationCycleSpecialCalculations (OrderDetailsItemId, CalibrationCycleStartDate, CalculationType,
        RangeStart, RangeEnd, ReferenceTemperature, ZValue)
    VALUES (@Item, @Cycle, N'F0', '2026-12-28T07:00:00', '2026-12-28T07:30:00', 121.1, 10);
    SET @Leftover = SCOPE_IDENTITY();
    INSERT dbo.CalibrationCycleSpecialCalculationChannels (CalibrationCycleSpecialCalculationId, ChannelNumber, F0Minutes)
    VALUES (@Leftover, 1, 99);

    /* the cycle, with no calculations of its own, moves back onto @Cycle (the row is revived) */
    INSERT #U EXEC dbo.UpdateCalibrationCycle @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @OriginalStartDate = @NewCycle, @CalibrationCycleStartDate = @Cycle,
        @CalibrationCycleEndDate = @End, @CalibrationCycleStatusId = @Status;
    INSERT #G EXEC dbo.GetCalibrationCycleSpecialCalculations @OrderDetailsItemId = @Item;
    INSERT @Out SELECT N'2b revive', N'leftovers on the revived row are retired, none moved, none returned',
        N'Revived / moved 0 / leftover deleted 1 / returned 0',
        CONCAT((SELECT Action FROM #U), N' / moved ', (SELECT MovedSpecialCalculations FROM #U),
               N' / leftover deleted ', (SELECT IsDeleted FROM dbo.CalibrationCycleSpecialCalculations
                                         WHERE CalibrationCycleSpecialCalculationId = @Leftover),
               N' / returned ', (SELECT COUNT(*) FROM #G WHERE CalibrationCycleStartDate = @CycleText)), NULL;
    DELETE #G; DELETE #U;

ROLLBACK TRANSACTION;


/* =============================================================================================
   Section 4 - the MBA-1030 report lock: an Open revision refuses a change (55001), not an
   unchanged re-save. Each case sets up and rolls back on its own (an error dooms the transaction).
   ============================================================================================= */
DECLARE @Od INT = (SELECT TOP (1) OrderDetailId FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item);
DECLARE @UserId INT = (SELECT TOP (1) ID FROM dbo.Users WHERE Email = @Email ORDER BY ID);
DECLARE @ErrNo INT;

BEGIN TRANSACTION;
    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    DELETE #S;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@Od, @Item, 1, @UserId, @UserId);
    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    INSERT @Out SELECT N'4 lock', N'an unchanged re-save passes while the report is being updated', N'2 NoChange',
        CONCAT((SELECT COUNT(*) FROM #S WHERE Outcome = N'NoChange'), N' NoChange'), NULL;
    DELETE #S;
ROLLBACK TRANSACTION;

SET @ErrNo = 0;
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@Od, @Item, 1, @UserId, @UserId);
    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @Cycle, @Calculations = @Both, @Apply = 1;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SET @ErrNo = ERROR_NUMBER();
END CATCH;
DELETE #S;
INSERT @Out SELECT N'4 lock', N'a changed save is refused while the report is being updated', N'55001', @ErrNo, NULL;

SET @ErrNo = 0;
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel, CalibratorId, OpenedByUserId)
    VALUES (@Od, @Item, 1, @UserId, @UserId);
    EXEC dbo.MoveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @OriginalStartDate = @Cycle, @NewStartDate = @NewCycle, @ReturnResult = 0;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SET @ErrNo = ERROR_NUMBER();
END CATCH;
INSERT @Out SELECT N'4 lock', N'the move is refused while the report is being updated', N'55001', @ErrNo, NULL;


/* =============================================================================================
   Section 3 - refusals
   ============================================================================================= */
DECLARE @R1 NVARCHAR(200) = N'"RangeStart":"2026-12-28T07:00:00Z","RangeEnd":"2026-12-28T07:30:00Z"';
DECLARE @Cases TABLE (Seq INT IDENTITY, Test NVARCHAR(100), Calcs NVARCHAR(MAX), Expected NVARCHAR(300));
INSERT @Cases (Test, Calcs, Expected) VALUES
 (N'not an array', N'{"Type":"F0"}', N'Calculations must be a JSON array.'),
 (N'an element that is not an object', N'[1]', N'Every calculation must be a JSON object.'),
 (N'a misspelled key', N'[{"type":"F0",' + @R1 + N',"Channels":[]}]',
  N'Unknown key in a calculation: only Type, RangeStart, RangeEnd, ReferenceTemperature, ZValue, ReferenceTemperatureChannel, ReferenceHumidityChannel and Channels are read.'),
 (N'no Channels', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10}]',
  N'Every calculation needs Channels, a JSON array.'),
 (N'an unknown channel key', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0":3}]}]',
  N'Unknown key in a channel: only Channel, F0Minutes, NotCalculated, GapSeconds, Average, Min and Max are read.'),
 (N'a time without the Z', N'[{"Type":"F0","RangeStart":"2026-12-28T07:00:00","RangeEnd":"2026-12-28T07:30:00Z","ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'RangeStart and RangeEnd are needed, in UTC: send them as yyyy-mm-ddThh:mi:ss.mmmZ (with the Z, no +hh:mm).'),
 (N'a month 13', N'[{"Type":"F0","RangeStart":"2026-13-28T07:00:00Z","RangeEnd":"2026-12-28T07:30:00Z","ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'RangeStart or RangeEnd is not a valid date and time: send yyyy-mm-ddThh:mi:ss.mmmZ.'),
 (N'the range backwards', N'[{"Type":"F0","RangeStart":"2026-12-28T07:30:00Z","RangeEnd":"2026-12-28T07:00:00Z","ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'RangeStart must be before RangeEnd.'),
 (N'an unknown type', N'[{"Type":"f0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'Type must be F0 or HumidityDistribution.'),
 (N'the same type twice',
  N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]},
     {"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":2}]}]',
  N'One calculation of each type per save.'),
 (N'F0 without ZValue', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'F0 needs ReferenceTemperature and ZValue, and takes no reference channels.'),
 (N'F0 with a zero ZValue', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":0,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'ZValue must be above 0.'),
 (N'a parameter that is not a number', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":"hot","ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'ReferenceTemperature and ZValue must be numbers.'),
 (N'humidity without its reference humidity channel', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"Channels":[{"Channel":1,"Average":45,"Min":44,"Max":46}]}]',
  N'HumidityDistribution needs ReferenceTemperatureChannel and ReferenceHumidityChannel, and takes no ReferenceTemperature or ZValue.'),
 (N'humidity with the same reference channel twice', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":3,"Channels":[{"Channel":1,"Average":45,"Min":44,"Max":46}]}]',
  N'The reference temperature and humidity channels must differ.'),
 (N'no channels', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[]}]',
  N'Every calculation needs at least one channel.'),
 (N'a channel twice', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1},{"Channel":1,"F0Minutes":2}]}]',
  N'A channel appears twice in one calculation.'),
 (N'a channel 1.5', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1.5,"F0Minutes":1}]}]',
  N'Channel, ReferenceTemperatureChannel and ReferenceHumidityChannel must be whole numbers above 0.'),
 (N'a channel 0', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":0,"F0Minutes":1}]}]',
  N'Channel, ReferenceTemperatureChannel and ReferenceHumidityChannel must be whole numbers above 0.'),
 (N'an F0 channel with neither value nor reason', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1}]}]',
  N'An F0 channel has either F0Minutes or NotCalculated.'),
 (N'an F0 channel with both value and reason', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1,"NotCalculated":"TooFewReadings"}]}]',
  N'An F0 channel has either F0Minutes or NotCalculated.'),
 (N'a negative F0', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":-1}]}]',
  N'F0Minutes must not be negative.'),
 (N'an unknown reason', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"NotCalculated":"Broken"}]}]',
  N'NotCalculated must be GapTooLong or TooFewReadings.'),
 (N'a gap with no GapSeconds', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"NotCalculated":"GapTooLong"}]}]',
  N'GapSeconds (above 0) goes with NotCalculated = GapTooLong, and only with it.'),
 (N'GapSeconds on too few readings', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"NotCalculated":"TooFewReadings","GapSeconds":5}]}]',
  N'GapSeconds (above 0) goes with NotCalculated = GapTooLong, and only with it.'),
 (N'humidity fields on an F0 channel', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1,"Average":4}]}]',
  N'An F0 channel takes no Average, Min or Max.'),
 (N'F0 on a humidity channel', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,"Channels":[{"Channel":1,"F0Minutes":1,"Average":45,"Min":44,"Max":46}]}]',
  N'A HumidityDistribution channel takes no F0Minutes, NotCalculated or GapSeconds.'),
 (N'a humidity channel without Max', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,"Channels":[{"Channel":1,"Average":45,"Min":44}]}]',
  N'A HumidityDistribution channel needs Average, Min and Max.'),
 (N'Min above Max', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,"Channels":[{"Channel":1,"Average":45,"Min":47,"Max":46}]}]',
  N'Min must not be greater than Max.'),
 (N'a value that is not a number', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,"Channels":[{"Channel":1,"Average":"n/a","Min":44,"Max":46}]}]',
  N'F0Minutes, GapSeconds, Average, Min and Max must be numbers.'),
 (N'a blank F0 (would read as 0)', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":""}]}]',
  N'F0Minutes, GapSeconds, Average, Min and Max must be numbers.'),
 (N'a blank Tref (would read as 0 C)', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":" ","ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'ReferenceTemperature and ZValue must be numbers.'),
 (N'an F0 too large for its column', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1e33}]}]',
  N'F0Minutes is out of range (at most 32 digits before the point).'),
 (N'a humidity too large for its column', N'[{"Type":"HumidityDistribution",' + @R1 + N',"ReferenceTemperatureChannel":3,"ReferenceHumidityChannel":4,"Channels":[{"Channel":1,"Average":1e13,"Min":44,"Max":46}]}]',
  N'Average, Min or Max is out of range (at most 12 digits before the point).'),
 (N'a gap too large for its column', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"NotCalculated":"GapTooLong","GapSeconds":1e16}]}]',
  N'GapSeconds is out of range (at most 15 digits before the point).'),
 (N'a Tref too large for its column', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":1e13,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1}]}]',
  N'ReferenceTemperature or ZValue is out of range (at most 12 digits before the point).'),
 (N'accepted: an F0 of 1e23 (350 C with the steam defaults)', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":121.1,"ZValue":10,"Channels":[{"Channel":1,"F0Minutes":1.2e23}]}]',
  N'(no error)'),
 (N'accepted: an exponent and a large F0 (dry heat)', N'[{"Type":"F0",' + @R1 + N',"ReferenceTemperature":170,"ZValue":20,"Channels":[{"Channel":1,"F0Minutes":3.2e9},{"Channel":2,"F0Minutes":1.5E-4}]}]',
  N'(no error)'),
 (N'accepted: an array after a newline and a tab', NCHAR(13) + NCHAR(10) + NCHAR(9) + N'[]', N'(no error)');

DECLARE @I INT = 1, @Max INT = (SELECT MAX(Seq) FROM @Cases), @Case NVARCHAR(MAX), @Exp NVARCHAR(300);
WHILE @I <= @Max
BEGIN
    SELECT @T = Test, @Case = Calcs, @Exp = Expected FROM @Cases WHERE Seq = @I;
    SET @Err = N'(no error)';
    BEGIN TRY
        BEGIN TRANSACTION;
        INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
            @CalibrationCycleStartDate = @Cycle, @Calculations = @Case, @Apply = 1;
        ROLLBACK TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET @Err = ERROR_MESSAGE();
    END CATCH;
    DELETE #S;
    INSERT @Out SELECT N'3 refuse', @T, @Exp, @Err, NULL;
    SET @I += 1;
END;

/* the cycle must be live, and the user known */
SET @Err = N'(no error)';
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = @Email, @OrderDetailsItemId = @Item,
        @CalibrationCycleStartDate = @NewCycle, @Calculations = N'[]', @Apply = 1;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    SET @Err = ERROR_MESSAGE();
END CATCH;
DELETE #S;
INSERT @Out SELECT N'3 refuse', N'a cycle that does not exist',
    N'No live calibration cycle starts at that time on this line.', @Err, NULL;

SET @Err = N'(no error)';
BEGIN TRY
    INSERT #S EXEC dbo.SaveCalibrationCycleSpecialCalculations @LoggedInUserEmail = N'nobody@example.invalid',
        @OrderDetailsItemId = @Item, @CalibrationCycleStartDate = @Cycle, @Calculations = N'[]';
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
END CATCH;
DELETE #S;
INSERT @Out SELECT N'3 refuse', N'an unknown user', N'Unknown user.', @Err, NULL;


UPDATE @Out SET Result = CASE WHEN Expected = Actual THEN N'PASS' ELSE N'FAIL' END;
SELECT Section, Test, Expected, Actual, Result FROM @Out
UNION ALL
SELECT N'total', CONCAT(SUM(CASE WHEN Result = N'PASS' THEN 1 ELSE 0 END), N' passed'), NULL,
       CONCAT(SUM(CASE WHEN Result = N'FAIL' THEN 1 ELSE 0 END), N' failed'), NULL
FROM @Out;
