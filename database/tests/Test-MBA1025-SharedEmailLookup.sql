/*
    Tests for MBA-1025: users that share an e-mail address
    ---------------------------------------------------------------------------------------------
    dbo.Users.Email has no unique index. Nine procedures used to find the caller with a scalar
    subquery, (SELECT ID FROM Users WHERE Email = @X), which raises error 512 "Subquery returned
    more than 1 value" for a shared address. They now take one row: the active one first, then the
    lowest id.

    Run with sqlcmd (sqlcmd -I -f 65001 -i ...): the file updates dbo.OrderDetailsItems directly,
    and that table has a filtered index, so QUOTED_IDENTIFIER must be ON. Several procedures under
    test return result sets of their own (AddCalibrationCycle its CycleUid, SetCalibrationRemarksLock
    its outcome); the PASS/FAIL table is the LAST result set, so a client that keeps only the first
    one does not show it.

    Run against a database where the nine procedures from this ticket are deployed. Anything other
    than 'PASS' in Result is a failure. Every case runs in a transaction of its own that is rolled
    back (most of these procedures run with XACT_ABORT ON, so an error dooms the transaction it
    happens in), and the file leaves the database as it found it. The lines used by cases 1-3 skip
    reports under correction (an Open dbo.CalibrationReportRevision), whose results are locked.

    The setup, inside each case's transaction: @Ghost, the user with the lowest id, gets @Live's
    address and is made inactive. @Live is an active user with a higher id. So a lookup by ID alone
    would pick the inactive @Ghost, and a scalar subquery would fail - each case expects @Live.
    Case 5b makes @Ghost active too and expects @Ghost: with two active rows, the lowest id wins.

    0   setup found, and no module in the database still has the scalar form
    1   AddCalibrationCycle            new cycle            CalibrationCycles.CreatedUserID
    2   AddCalibrationCycle            cycle saved again    CalibrationCycles.UpdateUserID
    3   AssignProductIdentificationData                     OrderDetailsItems.UpdateUserID
    4   AssignAdditionalEquipmentForOrderDetailsItems       AdditionalEquipment...UpdateUserID
    5   AssignValidatedStatusToOrderDevice (active check)   OrderDetailsItems.UpdateUserID
    6   SaveCalibrationRemarks                              CalibrationRemarks.CreatedByUserId
    7   SetCalibrationRemarksLock (writes no user)          RemarksLockedDate set, no error
    8   SaveSensorCoefficients                              ConversionParameters.UpdateUserID
    9   SaveMasterHumidityCorrectionPoints                  DeviceCorrectionSets.UpdateUserID
    10  SaveMasterSensorCorrectionsBatch                    DeviceCorrectionSets.UpdateUserID
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET NOCOUNT ON;

DROP TABLE IF EXISTS #Out;
CREATE TABLE #Out (Seq INT IDENTITY, Test NVARCHAR(90), Expected NVARCHAR(60), Actual NVARCHAR(400), Result NVARCHAR(10));

DECLARE @Ghost INT = (SELECT MIN(ID) FROM dbo.Users);
DECLARE @Live INT, @Email NVARCHAR(50);
SELECT TOP (1) @Live = ID, @Email = Email
FROM dbo.Users
WHERE IsActive = 1 AND ID > @Ghost AND NULLIF(LTRIM(RTRIM(Email)), N'') IS NOT NULL AND LEN(Email) <= 50
ORDER BY ID;

DECLARE @Err NVARCHAR(400), @Got INT, @GotDate DATETIME2(3);

/* ---- 0 ---- */
INSERT #Out SELECT N'0 setup: an active user above the lowest id', N'found',
       CONCAT(N'ghost ', @Ghost, N', live ', @Live),
       CASE WHEN @Live IS NOT NULL AND @Ghost < @Live THEN N'PASS' ELSE N'FAIL' END;

INSERT #Out SELECT N'0 no module still looks a user up with a scalar subquery', N'none',
       ISNULL(STRING_AGG(CONVERT(NVARCHAR(MAX), o.name), N', '), N'none'),
       CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
FROM sys.sql_modules AS m JOIN sys.objects AS o ON o.object_id = m.object_id
WHERE m.definition LIKE N'%(SELECT ID FROM [[]dbo].[[]Users] WHERE Email%'
   OR m.definition LIKE N'%(SELECT ID FROM dbo.Users WHERE Email%';

/* ---- 1 and 2: AddCalibrationCycle ---- */
DECLARE @Line INT = (SELECT TOP (1) cc.OrderDetailsItemId FROM dbo.CalibrationCycles AS cc
                     JOIN dbo.OrderDetailsItems AS oi ON oi.OrderDetailsItemId = cc.OrderDetailsItemId
                     WHERE cc.IsDeleted = 0
                       AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS r
                                       WHERE r.OrderDetailsItemId = cc.OrderDetailsItemId AND r.Status = N'Open')
                     ORDER BY cc.OrderDetailsItemId DESC);
DECLARE @T1 DATETIME2(0) = '2099-02-01T10:00:00';

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1025 test',
         @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL;
    SELECT @Got = CreatedUserID FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'1 AddCalibrationCycle: a new cycle is created by the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1025 test',
         @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL;
    UPDATE dbo.CalibrationCycles SET UpdateUserID = NULL WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
    EXEC dbo.AddCalibrationCycle @UserEmail = @Email, @OrderDetailsItemId = @Line,
         @CalibrationCycleStartDate = @T1, @CalibrationCycleEndDate = @T1, @CalibrationCycleName = N'MBA-1025 test, renamed',
         @UnitId = NULL, @TestedValue = NULL, @SpecificationReferenceIds = NULL;
    SELECT @Got = UpdateUserID FROM dbo.CalibrationCycles WHERE OrderDetailsItemId = @Line AND CalibrationCycleStartDate = @T1;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'2 AddCalibrationCycle: a saved-again cycle keeps "updated by"', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

/* ---- 3: AssignProductIdentificationData ---- */
DECLARE @Item INT = (SELECT TOP (1) i.OrderDetailsItemId FROM dbo.OrderDetailsItems AS i
                     WHERE i.IsDeleted = 0 AND i.MbaReportNumber LIKE N'%/%'
                       AND NOT EXISTS (SELECT 1 FROM dbo.CalibrationReportRevision AS r
                                       WHERE r.OrderDetailsItemId = i.OrderDetailsItemId AND r.Status = N'Open')
                     ORDER BY i.OrderDetailsItemId DESC);
DECLARE @OrderDetailId INT = (SELECT OrderDetailId FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item);

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    UPDATE dbo.OrderDetailsItems SET UpdateUserID = NULL WHERE OrderDetailsItemId = @Item;
    EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OrderDetailId,
         @OrderDetailsItemId = @Item, @Volume = 1;
    SELECT @Got = UpdateUserID FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'3 AssignProductIdentificationData: "updated by" is the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

/* ---- 4: AssignAdditionalEquipmentForOrderDetailsItems (only a changed name writes the user) ---- */
DECLARE @EqA NVARCHAR(MAX) = CONCAT(N'[{"OrderDetailsItemId":', @Item, N',"Equipment":[{"EquipmentNumber":"MBA-1025-TEST","EquipmentName":"A"}]}]');
DECLARE @EqB NVARCHAR(MAX) = REPLACE(@EqA, N'"EquipmentName":"A"', N'"EquipmentName":"B"');

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.AssignAdditionalEquipmentForOrderDetailsItems @UserEmail = @Email, @json = @EqA;
    EXEC dbo.AssignAdditionalEquipmentForOrderDetailsItems @UserEmail = @Email, @json = @EqB;
    SELECT @Got = MAX(UpdateUserID) FROM dbo.AdditionalEquipmentForOrderDetailsItems
    WHERE OrderDetailsItemId = @Item AND EquipmentNumber = N'MBA-1025-TEST';
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'4 AssignAdditionalEquipment...: "updated by" is the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

/* ---- 5 and 5b: AssignValidatedStatusToOrderDevice refuses inactive users ---- */
SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    UPDATE dbo.OrderDetailsItems SET UpdateUserID = NULL WHERE OrderDetailsItemId = @Item;
    EXEC dbo.AssignValidatedStatusToOrderDevice @UserEmail = @Email, @OrderDetailsItemId = @Item, @IsChecked = 1;
    SELECT @Got = UpdateUserID FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'5 AssignValidatedStatus: the active user passes the active check', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 1 WHERE ID = @Ghost;
    UPDATE dbo.OrderDetailsItems SET UpdateUserID = NULL WHERE OrderDetailsItemId = @Item;
    EXEC dbo.AssignValidatedStatusToOrderDevice @UserEmail = @Email, @OrderDetailsItemId = @Item, @IsChecked = 1;
    SELECT @Got = UpdateUserID FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @Item;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'5b AssignValidatedStatus: two active rows - the lowest id', CONCAT(N'user ', @Ghost),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Ghost THEN N'PASS' ELSE N'FAIL' END;

/* ---- 6 and 7: SaveCalibrationRemarks, SetCalibrationRemarksLock (a live, unlocked line) ---- */
DECLARE @RItem INT = (SELECT TOP (1) c.OrderDetailsItemId FROM dbo.CalibrationCycles AS c
                      WHERE c.IsDeleted = 0
                        AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS i
                             WHERE i.OrderDetailsItemId = c.OrderDetailsItemId AND i.IsDeleted = 0) = 1
                        AND EXISTS (SELECT 1 FROM dbo.OrderDetailsItems AS i
                                    WHERE i.OrderDetailsItemId = c.OrderDetailsItemId AND i.RemarksLockedDate IS NULL)
                      ORDER BY c.OrderDetailsItemId DESC);

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.SaveCalibrationRemarks @Email, @RItem, N'Report', NULL, N'[{"Text":"MBA-1025 test"}]', 1;
    SELECT TOP (1) @Got = CreatedByUserId FROM dbo.CalibrationRemarks
    WHERE OrderDetailsItemId = @RItem AND Scope = N'Report' AND IsDeleted = 0 ORDER BY CalibrationRemarkId DESC;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'6 SaveCalibrationRemarks: the remark is created by the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

SELECT @Err = NULL, @GotDate = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.SetCalibrationRemarksLock @Email, @RItem, 1;
    SELECT @GotDate = RemarksLockedDate FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @RItem;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'7 SetCalibrationRemarksLock: locks without an error', N'locked',
       COALESCE(@Err, IIF(@GotDate IS NULL, N'not locked', N'locked')),
       CASE WHEN @Err IS NULL AND @GotDate IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

/* ---- 8: SaveSensorCoefficients (a live sensor whose MabaID is its own) ---- */
DECLARE @SD INT, @SMaba NVARCHAR(50);
SELECT TOP (1) @SD = MIN(md.ID), @SMaba = LTRIM(RTRIM(md.MabaID))
FROM dbo.MeasurementDevices AS md
WHERE md.IsDeleted = 0 AND NULLIF(LTRIM(RTRIM(md.MabaID)), N'') IS NOT NULL
GROUP BY LTRIM(RTRIM(md.MabaID))
HAVING COUNT(*) = 1
ORDER BY MIN(md.ID);

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    /* values no sensor holds, so the save is never a NoChange */
    EXEC dbo.SaveSensorCoefficients @LoggedInUserEmail = @Email, @MabaID = @SMaba,
         @RTP = 100.0010251, @A4 = -0.0188349, @B4 = 0.00064590173677, @A7 = -0.01943119,
         @B7 = -0.00032928408, @C7 = 0.00022327774, @Apply = 1;
    SELECT TOP (1) @Got = UpdateUserID FROM dbo.ConversionParameters
    WHERE MeasurementDevicesId = @SD AND IsDeleted = 0 ORDER BY ConversionParameterId DESC;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'8 SaveSensorCoefficients: saved by the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

/* ---- 9: SaveMasterHumidityCorrectionPoints (a live master with a unique MabaID) ---- */
SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    EXEC dbo.SaveMasterHumidityCorrectionPoints @LoggedInUserEmail = @Email, @MeasurementDevicesId = @SD,
         @Data = N'[{"Temperature":23,"Reference":50,"Reading":50.0},{"Temperature":23,"Reference":10,"Reading":10.4}]',
         @Note = N'MBA-1025 test', @Apply = 1;
    SELECT TOP (1) @Got = UpdateUserID FROM dbo.DeviceCorrectionSets
    WHERE MeasurementDevicesId = @SD AND CorrectionMethodId = 2 ORDER BY DeviceCorrectionSetId DESC;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'9 SaveMasterHumidityCorrectionPoints: saved by the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;

/* ---- 10: SaveMasterSensorCorrectionsBatch (a master with one current temperature-type certificate) ---- */
DECLARE @MD INT, @MQ INT;
WITH LiveSets AS
(
    SELECT DISTINCT s.MeasurementDevicesId, s.MeasurementId
    FROM dbo.DeviceCorrectionSets AS s
    JOIN dbo.MeasurementDevices AS md ON md.ID = s.MeasurementDevicesId AND md.IsDeleted = 0
    WHERE s.IsDeleted = 0 AND s.CorrectionMethodId = 1
)
SELECT TOP (1) @MD = MeasurementDevicesId, @MQ = MIN(MeasurementId)
FROM LiveSets
GROUP BY MeasurementDevicesId HAVING COUNT(*) = 1
ORDER BY MeasurementDevicesId;

SELECT @Err = NULL, @Got = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.Users SET Email = @Email, IsActive = 0 WHERE ID = @Ghost;
    /* points no certificate holds, so the save is never a NoChange */
    EXEC dbo.SaveMasterSensorCorrectionsBatch @Email, @MD,
         N'[{"Reference":0,"Reading":0.0371},{"Reference":100,"Reading":100.1029}]', @MQ, NULL, NULL, 1;
    SELECT TOP (1) @Got = UpdateUserID FROM dbo.DeviceCorrectionSets
    WHERE MeasurementDevicesId = @MD AND MeasurementId = @MQ AND CorrectionMethodId = 1 ORDER BY DeviceCorrectionSetId DESC;
    ROLLBACK;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    SET @Err = CONCAT(ERROR_NUMBER(), N': ', ERROR_MESSAGE());
END CATCH;
INSERT #Out SELECT N'10 SaveMasterSensorCorrectionsBatch: saved by the active user', CONCAT(N'user ', @Live),
       COALESCE(@Err, CONCAT(N'user ', @Got)), CASE WHEN @Err IS NULL AND @Got = @Live THEN N'PASS' ELSE N'FAIL' END;
GO

SELECT Seq, Test, Expected, Actual, Result FROM #Out ORDER BY Seq;
DROP TABLE #Out;
