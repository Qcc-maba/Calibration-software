/*
    MBA-1094: ClientRowId and the station's delivery mode of
    dbo.AssignMeasurmentPointsToOrderDetailsItemsV2.                               Writes and rolls back.

    1-2  a page save stores ClientRowId; the same row sent again without a stored id updates it
    3-7  delivery outcomes: AlreadyThere (nothing written), Updated (Base matches), Conflict (someone else
         changed the row: the database keeps its values), Inserted (with its new id), Gone (deleted row)
    8    a delivery with no points still answers (an empty result set)
    9    the read procedures return ClientRowId
    10-13 review of #145: a lost answer's row edited again (Base null) is Updated; a point without a
         channel is NotSaved, not inserted; a change of the compensation flag alone is written; two
         points with one ClientRowId are refused
    14-17 review round 2: a lost answer's row someone edited since is Conflict; a paired point without
         a channel still refuses the save (MBA-802); a Base without the flag over a compensated row is
         Updated; stored rows sharing a ClientRowId do not block a save
    18-19 review round 3: a lost answer's row re-saved unchanged by a page (UpdatedDate set) is still
         Updated, compared with the station's Previous values; two points with the ClientRowId of a
         deleted row are both Gone, not refused

    Run on the local test copy:
        Invoke-CalibratorStageLocalSqlFile.ps1 -Database CalibratorStageTest -Path database\tests\Test-MeasurmentPointsClientRowId.sql
    Every row of the result should read PASS.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

/* the copies scramble e-mails, so any user will do */
DECLARE @UserEmail NVARCHAR(255) = (SELECT TOP 1 Email FROM dbo.Users WHERE Email IS NOT NULL ORDER BY ID);

/* any device on a work plan whose report is not being updated (MBA-1030 would refuse the writes) */
DECLARE @ItemId INT;
SELECT TOP 1 @ItemId = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
WHERE od.OrderWorkPlanId IS NOT NULL AND i.IsDeleted = 0
  AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS rv
                  WHERE rv.OrderDetailsItemId = i.OrderDetailsItemId AND rv.Status = N'Open')
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @Results TABLE (Step NVARCHAR(100), Result NVARCHAR(10), Detail NVARCHAR(300));
DECLARE @Out TABLE (ClientRowId UNIQUEIDENTIFIER, PointId INT, Outcome NVARCHAR(20));

DECLARE @A UNIQUEIDENTIFIER = NEWID(), @B UNIQUEIDENTIFIER = NEWID(), @C UNIQUEIDENTIFIER = NEWID();
DECLARE @Head NVARCHAR(100) = CONCAT(N'[{"OrderDetailsItemId":', @ItemId);
DECLARE @Data NVARCHAR(MAX), @Id INT, @Count INT, @Value DECIMAL(18,6), @Updated DATETIME;

BEGIN TRAN;

/* 1. A page save of a new row stores its ClientRowId. */
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.1,"NominalValue":20,"ClientRowId":"', @A, N'"}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*), @Id = MIN(MeasurmentPointsToOrderDetailsItemId)
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @A;
INSERT INTO @Results VALUES (N'1. page save stores ClientRowId', IIF(@Count = 1, N'PASS', N'FAIL'), CONCAT(@Count, N' row(s)'));

/* 2. The same row again, still without a stored id: updated, not inserted twice. */
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.2,"NominalValue":20,"ClientRowId":"', @A, N'"}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*), @Value = MAX(MasterValue)
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @A;
INSERT INTO @Results VALUES (N'2. repeated ClientRowId updates the row',
    IIF(@Count = 1 AND @Value = 20.2, N'PASS', N'FAIL'), CONCAT(@Count, N' row(s), master ', @Value));

/* 3. Delivery of what the row already holds: AlreadyThere, nothing written (UpdatedDate unchanged). */
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET UpdatedDate = '2000-01-01' WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.2,"NominalValue":20,"ClientRowId":"', @A,
                   N'","Base":{"ChannelNumber":99,"MasterValue":20.1,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Updated = UpdatedDate FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
INSERT INTO @Results SELECT N'3. delivery of the same values: AlreadyThere',
    IIF(COUNT(*) = 1 AND MAX(Outcome) = N'AlreadyThere' AND MAX(PointId) = @Id AND @Updated = '2000-01-01', N'PASS', N'FAIL'),
    CONCAT(MAX(Outcome), N', updated ', CONVERT(NVARCHAR(30), @Updated, 126)) FROM @Out;
DELETE FROM @Out;

/* 4. Delivery whose Base is what the row holds: Updated. */
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.3,"NominalValue":20,"ClientRowId":"', @A,
                   N'","Base":{"ChannelNumber":99,"MasterValue":20.2,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Value = MasterValue FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
INSERT INTO @Results SELECT N'4. delivery over an unchanged row: Updated',
    IIF(MAX(Outcome) = N'Updated' AND @Value = 20.3, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N', master ', @Value) FROM @Out;
DELETE FROM @Out;

/* 5. Someone else changed the row since the station's Base: Conflict, the database keeps its value. */
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET MasterValue = 25.5 WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"MeasurmentPointsToOrderDetailsItemId":', @Id,
                   N',"ChannelNumber":99,"MasterValue":20.4,"NominalValue":20,"ClientRowId":"', @A,
                   N'","Base":{"ChannelNumber":99,"MasterValue":20.3,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Value = MasterValue FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
INSERT INTO @Results SELECT N'5. row changed elsewhere: Conflict, DB kept',
    IIF(MAX(Outcome) = N'Conflict' AND @Value = 25.5, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N', master ', @Value) FROM @Out;
DELETE FROM @Out;

/* 6. A new row delivered: Inserted, with the id it got; delivered again: AlreadyThere, still one row. */
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":19.95,"NominalValue":20,"ClientRowId":"', @B,
                   N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*), @Id = MIN(MeasurmentPointsToOrderDetailsItemId)
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @B;
INSERT INTO @Results SELECT N'6. new row: Inserted with its id, then AlreadyThere',
    IIF(@Count = 1 AND STRING_AGG(Outcome, N',') WITHIN GROUP (ORDER BY Outcome DESC) = N'Inserted,AlreadyThere'
        AND MIN(PointId) = @Id AND MAX(PointId) = @Id, N'PASS', N'FAIL'),
    CONCAT(STRING_AGG(Outcome, N','), N'; ', @Count, N' row(s)') FROM @Out;
DELETE FROM @Out;

/* 7. A row deleted from the database is not written back by a delivery. */
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET IsDeleted = 1 WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":19.96,"NominalValue":20,"ClientRowId":"', @B,
                   N'","Base":{"ChannelNumber":99,"MeasuredValue":19.95,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @B;
INSERT INTO @Results SELECT N'7. deleted row: Gone, not inserted again',
    IIF(MAX(Outcome) = N'Gone' AND @Count = 0, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N'; ', @Count, N' live row(s)') FROM @Out;
DELETE FROM @Out;

/* 8. A delivery with no points answers with an empty result set (and writes nothing). */
DECLARE @Answered BIT = 0;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[]}]');
BEGIN TRY
    INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
    SET @Answered = 1;
END TRY
BEGIN CATCH
    SET @Answered = 0;
END CATCH;
INSERT INTO @Results SELECT N'8. empty delivery answers, no outcomes',
    IIF(@Answered = 1 AND COUNT(*) = 0, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' outcome(s)') FROM @Out;

/* the page save in step 1 also works without any ClientRowId (older app build) */
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":30.5,"NominalValue":30}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId IS NULL AND MasterValue = 30.5;
INSERT INTO @Results VALUES (N'8b. save without ClientRowId inserts as before', IIF(@Count = 1, N'PASS', N'FAIL'), CONCAT(@Count, N' row(s)'));

/* 10. The station's own row, inserted but its answer lost: edited again with Base null -> Updated. */
DECLARE @D UNIQUEIDENTIFIER = NEWID();
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":18.1,"NominalValue":18,"ClientRowId":"', @D, N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
DELETE FROM @Out;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":18.2,"NominalValue":18,"ClientRowId":"', @D, N'","Base":null,"Previous":[{"ChannelNumber":99,"MeasuredValue":18.1,"NominalValue":18}]}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*), @Value = MAX(MeasuredValue)
FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @D;
INSERT INTO @Results SELECT N'10. own row after a lost answer, Base null: Updated',
    IIF(MAX(Outcome) = N'Updated' AND @Count = 1 AND @Value = 18.2, N'PASS', N'FAIL'),
    CONCAT(MAX(Outcome), N', ', @Count, N' row(s), measured ', @Value) FROM @Out;
DELETE FROM @Out;

/* 11. A point without a channel is not inserted, and not reported as Inserted. */
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"MeasuredValue":17.5,"NominalValue":17,"ClientRowId":"', @C, N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Count = COUNT(*) FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND ClientRowId = @C;
INSERT INTO @Results SELECT N'11. no channel: NotSaved, nothing inserted',
    IIF(MAX(Outcome) = N'NotSaved' AND @Count = 0, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N'; ', @Count, N' row(s)') FROM @Out;
DELETE FROM @Out;

/* 12. Only the compensation flag changes (Base as stored): written, not AlreadyThere. */
SELECT @Id = MeasurmentPointsToOrderDetailsItemId FROM dbo.MeasurmentPointsToOrderDetailsItems
WHERE OrderDetailsItemId = @ItemId AND IsDeleted = 0 AND ClientRowId = @A;
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET MasterValue = 20.3, MasterValueIsCompensated = 0 WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointsToOrderDetailsItemId":', @Id,
                   N',"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.3,"NominalValue":20,"MasterValueIsCompensated":true,"ClientRowId":"', @A,
                   N'","Base":{"ChannelNumber":99,"MasterValue":20.3,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
DECLARE @Flag BIT = (SELECT MasterValueIsCompensated FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @Id);
INSERT INTO @Results SELECT N'12. compensation flag alone: Updated and stored',
    IIF(MAX(Outcome) = N'Updated' AND @Flag = 1, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N', flag ', @Flag) FROM @Out;
DELETE FROM @Out;

/* 14. Lost answer, but someone saved the row since (UpdatedDate set): Conflict, their value kept. */
DECLARE @F UNIQUEIDENTIFIER = NEWID();
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":16.1,"NominalValue":16,"ClientRowId":"', @F, N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
DELETE FROM @Out;
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET MeasuredValue = 16.5, UpdatedDate = SYSUTCDATETIME()
WHERE OrderDetailsItemId = @ItemId AND ClientRowId = @F;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":16.2,"NominalValue":16,"ClientRowId":"', @F, N'","Base":null,"Previous":[{"ChannelNumber":99,"MeasuredValue":16.1,"NominalValue":16}]}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Value = MeasuredValue FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND ClientRowId = @F;
INSERT INTO @Results SELECT N'14. lost answer, edited since: Conflict, DB kept',
    IIF(MAX(Outcome) = N'Conflict' AND @Value = 16.5, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N', measured ', @Value) FROM @Out;
DELETE FROM @Out;

/* 18. Lost answer, then a page re-saves the device unchanged (UpdatedDate set): still Updated. */
DECLARE @K UNIQUEIDENTIFIER = NEWID();
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":15.1,"NominalValue":15,"ClientRowId":"', @K, N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
DELETE FROM @Out;
DECLARE @KId INT = (SELECT MeasurmentPointsToOrderDetailsItemId FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE OrderDetailsItemId = @ItemId AND ClientRowId = @K);
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointsToOrderDetailsItemId":', @KId, N',"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":15.1,"NominalValue":15}]}]');
EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":15.2,"NominalValue":15,"ClientRowId":"', @K,
                   N'","Base":null,"Previous":[{"ChannelNumber":99,"MeasuredValue":15.1,"NominalValue":15}]}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
SELECT @Value = MeasuredValue FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE MeasurmentPointsToOrderDetailsItemId = @KId;
INSERT INTO @Results SELECT N'18. lost answer, unchanged re-save between: Updated',
    IIF(MAX(Outcome) = N'Updated' AND @Value = 15.2, N'PASS', N'FAIL'), CONCAT(MAX(Outcome), N', measured ', @Value) FROM @Out;
DELETE FROM @Out;

/* 19. Two points carrying the ClientRowId of a deleted row: Gone twice, not refused. */
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET IsDeleted = 1 WHERE MeasurmentPointsToOrderDetailsItemId = @KId;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":1,"ClientRowId":"', @K,
                   N'","Base":null},{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":98,"MeasuredValue":2,"ClientRowId":"', @K, N'","Base":null}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
INSERT INTO @Results SELECT N'19. deleted row id twice: Gone, Gone',
    IIF(COUNT(*) = 2 AND MIN(Outcome) = N'Gone' AND MAX(Outcome) = N'Gone', N'PASS', N'FAIL'), STRING_AGG(Outcome, N',') FROM @Out;
DELETE FROM @Out;

/* 16. Stored row compensated (flag 1), Base without the flag: Updated, not Conflict. */
UPDATE dbo.MeasurmentPointsToOrderDetailsItems SET MasterValue = 20.3, MasterValueIsCompensated = 1 WHERE MeasurmentPointsToOrderDetailsItemId = @Id;
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointsToOrderDetailsItemId":', @Id,
                   N',"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MasterValue":20.3,"MeasuredValue":20.1,"NominalValue":20,"ClientRowId":"', @A,
                   N'","Base":{"ChannelNumber":99,"MasterValue":20.3,"NominalValue":20}}]}]');
INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
INSERT INTO @Results SELECT N'16. compensated row, Base without flag: Updated',
    IIF(MAX(Outcome) = N'Updated', N'PASS', N'FAIL'), MAX(Outcome) FROM @Out;
DELETE FROM @Out;

/* 17. Two stored rows sharing a ClientRowId (an old duplicate) do not block a page save of the device. */
DECLARE @G UNIQUEIDENTIFIER = NEWID(), @Saved BIT = 0;
INSERT INTO dbo.MeasurmentPointsToOrderDetailsItems (OrderDetailsItemId, SensorMeasurementDeviceId, MeasurmentPointName,
    MeasurmentPointCoordX, MeasurmentPointCoordY, ChannelNumber, ClientRowId)
VALUES (@ItemId, 843, N'', 0, 0, 97, @G), (@ItemId, 843, N'', 0, 0, 96, @G);
DECLARE @G1 INT = (SELECT MIN(MeasurmentPointsToOrderDetailsItemId) FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE ClientRowId = @G);
DECLARE @G2 INT = (SELECT MAX(MeasurmentPointsToOrderDetailsItemId) FROM dbo.MeasurmentPointsToOrderDetailsItems WHERE ClientRowId = @G);
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointsToOrderDetailsItemId":', @G1, N',"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":97,"MeasuredValue":3,"ClientRowId":"', @G,
                   N'"},{"MeasurmentPointsToOrderDetailsItemId":', @G2, N',"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":96,"MeasuredValue":4,"ClientRowId":"', @G, N'"}]}]');
BEGIN TRY
    EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
    SET @Saved = 1;
END TRY
BEGIN CATCH
    SET @Saved = 0;
END CATCH;
INSERT INTO @Results VALUES (N'17. stored rows sharing a ClientRowId still save', IIF(@Saved = 1, N'PASS', N'FAIL'), N'');

ROLLBACK;

/* 15. A paired point without a channel in a delivery still refuses the save (MBA-802), not NotSaved. */
DECLARE @PairRefused BIT = 0, @H UNIQUEIDENTIFIER = NEWID(), @P UNIQUEIDENTIFIER = NEWID();
SET @Data = CONCAT(@Head, N',"Delivery":true,"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"MeasuredValue":50,"ClientRowId":"', @H,
                   N'","PairId":"', @P, N'","Base":null},{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":95,"MeasuredValue":20,"ClientRowId":"', NEWID(),
                   N'","PairId":"', @P, N'","Base":null}]}]');
BEGIN TRY
    BEGIN TRAN;
    INSERT INTO @Out EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
    IF @@TRANCOUNT > 0 ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @PairRefused = IIF(ERROR_NUMBER() = 51000, 1, 0);
END CATCH;
DELETE FROM @Out;
INSERT INTO @Results VALUES (N'15. paired point without channel refused (51000)', IIF(@PairRefused = 1, N'PASS', N'FAIL'), N'');

/* 13. Two points of one save with the same ClientRowId are refused. */
DECLARE @Refused BIT = 0, @E UNIQUEIDENTIFIER = NEWID();
SET @Data = CONCAT(@Head, N',"Points":[{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":99,"MeasuredValue":1,"ClientRowId":"', @E,
                   N'"},{"MeasurmentPointName":"","MeasurmentPointCoordX":0,"MeasurmentPointCoordY":0,"ChannelNumber":98,"MeasuredValue":2,"ClientRowId":"', @E, N'"}]}]');
BEGIN TRY
    BEGIN TRAN;
    EXEC dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 @LoggedInUserEmail = @UserEmail, @Data = @Data;
    IF @@TRANCOUNT > 0 ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Refused = IIF(ERROR_NUMBER() = 51000, 1, 0);
END CATCH;
INSERT INTO @Results VALUES (N'13. duplicate ClientRowId in one save refused', IIF(@Refused = 1, N'PASS', N'FAIL'), N'');

/* 9. The read procedures return the column. */
INSERT INTO @Results
SELECT N'9. read procedures return ClientRowId', IIF(COUNT(*) = 2, N'PASS', N'FAIL'), CONCAT(COUNT(*), N' of 2')
FROM (SELECT name FROM sys.dm_exec_describe_first_result_set(
          N'EXEC dbo.GetCalibrationValuesForOrderDetailItem @OrderDetailId = 1, @OrderDetailsItemId = 1', NULL, 0)
      WHERE name = N'ClientRowId'
      UNION ALL
      SELECT name FROM sys.dm_exec_describe_first_result_set(
          N'EXEC dbo.GetCalibrationValuesForManyOrderDetailItems @OrderDetailsItemIds = N''1'', @OrderDetailIds = N''1''', NULL, 0)
      WHERE name = N'ClientRowId') AS c;

SELECT @ItemId AS ItemId, * FROM @Results;
