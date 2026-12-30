/*
    Tests for the thermocouple types and their ASTM E230 tables                          MBA-1038
    ---------------------------------------------------------------------------------------------
    Run after dbo.ThermocoupleTypes, dbo.ThermocoupleReferencePoints, the OrderDetailsItems column,
    the procedures and database/data/Load-ThermocoupleReferencePoints.sql (@Apply = 1). Anything
    other than 'PASS' in Result is a failure. Every write happens inside a transaction that is
    rolled back, so the file leaves the database as it found it.

    The tables are judged against values printed in NIST Monograph 175 / ASTM E230, typed here as
    literals, never against the load script's own data.
*/
SET NOCOUNT ON;

DECLARE @Out TABLE (Seq INT IDENTITY, Section NVARCHAR(12), Test NVARCHAR(90),
                    Expected NVARCHAR(60), Actual NVARCHAR(60), Result NVARCHAR(60));

/* ---- 1 types ------------------------------------------------------------------------------ */
INSERT @Out SELECT N'1 types', N'six active types', N'6',
       CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 6 THEN N'PASS' ELSE N'FAIL' END
FROM dbo.ThermocoupleTypes WHERE IsActive = 1 AND Code IN ('T','S','R','K','J','E');

INSERT @Out SELECT N'1 types', CONCAT(N'type ', e.Code, N' range and table'),
       CONCAT(e.MinC, N'..', e.MaxC, N' ', e.Tbl),
       ISNULL(CONCAT(CAST(t.SupportedMinC AS INT), N'..', CAST(t.SupportedMaxC AS INT), N' ', t.AstmTable), N'missing'),
       CASE WHEN t.SupportedMinC = e.MinC AND t.SupportedMaxC = e.MaxC AND t.AstmTable = e.Tbl THEN N'PASS' ELSE N'FAIL' END
FROM (VALUES ('T', -270, 400, N'Table 22'), ('S', -50, 1768, N'Table 20'), ('R', -50, 1768, N'Table 18'),
             ('K', -270, 1372, N'Table 14'), ('J', -210, 1200, N'Table 12'), ('E', -270, 1000, N'Table 10'))
     AS e (Code, MinC, MaxC, Tbl)
LEFT JOIN dbo.ThermocoupleTypes AS t ON t.Code = e.Code;

/* ---- 2 tables ----------------------------------------------------------------------------- */
INSERT @Out SELECT N'2 tables', CONCAT(N'type ', e.Code, N' covers ', e.MinC, N'..', e.MaxC, N' every degree'),
       CAST(e.MaxC - e.MinC + 1 AS NVARCHAR(10)),
       CONCAT(COUNT(p.TemperatureC), N' (', MIN(p.TemperatureC), N'..', MAX(p.TemperatureC), N')'),
       CASE WHEN COUNT(p.TemperatureC) = e.MaxC - e.MinC + 1 AND MIN(p.TemperatureC) = e.MinC
                 AND MAX(p.TemperatureC) = e.MaxC THEN N'PASS' ELSE N'FAIL' END
FROM (VALUES ('T', -270, 400), ('S', -50, 1768), ('R', -50, 1768), ('K', -270, 1372), ('J', -210, 1200),
             ('E', -270, 1000)) AS e (Code, MinC, MaxC)
LEFT JOIN dbo.ThermocoupleReferencePoints AS p ON p.ThermocoupleType = e.Code
GROUP BY e.Code, e.MinC, e.MaxC;

/* published values, NIST Monograph 175 */
INSERT @Out SELECT N'2 tables', CONCAT(N'type ', e.Code, N' at ', e.TempC, N' degC'),
       CAST(e.Mv AS NVARCHAR(20)), ISNULL(CAST(p.EmfMv AS NVARCHAR(20)), N'missing'),
       CASE WHEN p.EmfMv = e.Mv THEN N'PASS' ELSE N'FAIL' END
FROM (VALUES ('T', 100, 4.279), ('T', -200, -5.603), ('T', 370, 19.030),
             ('K', 100, 4.096), ('K', 1000, 41.276), ('K', -200, -5.891),
             ('J', 100, 5.269), ('J', 760, 42.919),
             ('E', 100, 6.319), ('E', -200, -8.825),
             ('R', 100, 0.647), ('R', 1000, 10.506),
             ('S', 100, 0.646), ('S', 1000, 9.587)) AS e (Code, TempC, Mv)
LEFT JOIN dbo.ThermocoupleReferencePoints AS p ON p.ThermocoupleType = e.Code AND p.TemperatureC = e.TempC;

INSERT @Out SELECT N'2 tables', N'every table rises strictly with temperature', N'0 steps that do not',
       CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
FROM dbo.ThermocoupleReferencePoints AS p
JOIN dbo.ThermocoupleReferencePoints AS n
  ON n.ThermocoupleType = p.ThermocoupleType AND n.TemperatureC = p.TemperatureC + 1
WHERE n.EmfMv <= p.EmfMv;

INSERT @Out SELECT N'2 tables', N'0 degC is 0.000 mV on every type (reference junction)', N'6',
       CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 6 THEN N'PASS' ELSE N'FAIL' END
FROM dbo.ThermocoupleReferencePoints WHERE TemperatureC = 0 AND EmfMv = 0;

/* ---- 3 read procedures -------------------------------------------------------------------- */
DROP TABLE IF EXISTS #Types;
CREATE TABLE #Types (Code CHAR(1), AstmTable NVARCHAR(20), SupportedMinC DECIMAL(9,3),
                     SupportedMaxC DECIMAL(9,3), TableMinC INT, TableMaxC INT);
INSERT #Types EXEC dbo.GetThermocoupleTypes;
INSERT @Out SELECT N'3 reads', N'GetThermocoupleTypes: six types, K table to 1372', N'6, 1372',
       CONCAT(COUNT(*), N', ', MAX(CASE WHEN Code = 'K' THEN TableMaxC END)),
       CASE WHEN COUNT(*) = 6 AND MAX(CASE WHEN Code = 'K' THEN TableMaxC END) = 1372 THEN N'PASS' ELSE N'FAIL' END
FROM #Types;

DROP TABLE IF EXISTS #Pts;
CREATE TABLE #Pts (Seq INT IDENTITY, TemperatureC INT, EmfMv DECIMAL(9,3));
INSERT #Pts (TemperatureC, EmfMv) EXEC dbo.GetThermocoupleReferencePoints @ThermocoupleType = 'K';
INSERT @Out SELECT N'3 reads', N'GetThermocoupleReferencePoints K: 1643 points, by mV', N'1643, -6.458 first',
       CONCAT(COUNT(*), N', ', MAX(CASE WHEN Seq = 1 THEN EmfMv END), N' first'),
       CASE WHEN COUNT(*) = 1643 AND MAX(CASE WHEN Seq = 1 THEN EmfMv END) = -6.458 THEN N'PASS' ELSE N'FAIL' END
FROM #Pts;

DELETE #Pts;
INSERT #Pts (TemperatureC, EmfMv) EXEC dbo.GetThermocoupleReferencePoints @ThermocoupleType = 'X';
INSERT @Out SELECT N'3 reads', N'GetThermocoupleReferencePoints of an unknown type: no rows', N'0',
       CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
FROM #Pts;

INSERT @Out SELECT N'3 reads', N'GetOrderDetailsDevices returns ThermocoupleType', N'yes',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID('dbo.GetOrderDetailsDevices')) LIKE N'%odi.\[ThermocoupleType\]%' ESCAPE '\'
            THEN N'yes' ELSE N'no' END,
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID('dbo.GetOrderDetailsDevices')) LIKE N'%odi.\[ThermocoupleType\]%' ESCAPE '\'
            THEN N'PASS' ELSE N'FAIL' END;


/* ---- 4 save on page 1 --------------------------------------------------------------------- */
/* Every case runs in its own transaction, rolled back in the CATCH when a refusal left it doomed,
   so one case's error cannot fail the next (review of #124). */
DECLARE @Email NVARCHAR(255) = (SELECT TOP (1) Email FROM dbo.Users WHERE Email IS NOT NULL AND IsActive = 1 ORDER BY ID);
DECLARE @OdId INT, @ItemId INT;
SELECT TOP (1) @OdId = i.OrderDetailId, @ItemId = i.OrderDetailsItemId
FROM dbo.OrderDetailsItems AS i
WHERE i.IsDeleted = 0 AND i.ThermocoupleType IS NULL AND i.RemarksLockedDate IS NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId) = 1
ORDER BY i.OrderDetailsItemId DESC;

DECLARE @Ret TABLE (OrderDetailsItemId INT);
DECLARE @Got CHAR(1), @Err NVARCHAR(400), @SerialBefore NVARCHAR(100), @SerialAfter NVARCHAR(100);

/* 4a set, leave, clear */
BEGIN TRANSACTION;
    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N' k ';
    SELECT @Got = ThermocoupleType FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
    INSERT @Out SELECT N'4 save', N'" k " is saved as K', N'K', COALESCE(@Got, N'NULL'),
           CASE WHEN @Got COLLATE Latin1_General_100_BIN2 = 'K' THEN N'PASS' ELSE N'FAIL' END;

    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @VisualCheck = N'MBA-1038 test';
    SELECT @Got = ThermocoupleType FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
    INSERT @Out SELECT N'4 save', N'a save without the parameter leaves it', N'K', COALESCE(@Got, N'NULL'),
           CASE WHEN @Got = 'K' THEN N'PASS' ELSE N'FAIL' END;

    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N'';
    SELECT @Got = ThermocoupleType FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
    INSERT @Out SELECT N'4 save', N''''' clears it', N'NULL', COALESCE(@Got, N'NULL'),
           CASE WHEN @Got IS NULL THEN N'PASS' ELSE N'FAIL' END;
ROLLBACK TRANSACTION;

/* 4b an unsupported type is refused before anything is written. Plain EXEC, not INSERT ... EXEC: a THROW caught
   from INSERT ... EXEC dooms the transaction (XACT_STATE() = -1) and the row could not be read back; after plain EXEC
   it stays usable, so what the refusal left written is read inside it, before the rollback (review of #124). */
SET @Err = NULL;
SET @Got = NULL;
SET @SerialAfter = NULL;
SELECT @SerialBefore = SerialNumber FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N'N', @SerialNumber = N'MBA-1038-should-not-save';
    SELECT @Got = ThermocoupleType, @SerialAfter = SerialNumber FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() = 1
        SELECT @Got = ThermocoupleType, @SerialAfter = SerialNumber FROM dbo.OrderDetailsItems WHERE OrderDetailsItemId = @ItemId;
    ELSE
        SET @Err = CONCAT(N'transaction doomed, nothing could be read: ', @Err);
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'an unsupported type (N) is refused and nothing is written', N'refused, none, serial kept',
       CONCAT(IIF(@Err LIKE N'ThermocoupleType is not a supported%', N'refused', ISNULL(LEFT(@Err, 30), N'accepted')),
              N', ', COALESCE(@Got, N'none'), N', ',
              IIF(ISNULL(@SerialAfter, N'') = ISNULL(@SerialBefore, N''), N'serial kept', N'serial changed')),
       CASE WHEN @Err LIKE N'ThermocoupleType is not a supported%' AND @Got IS NULL
                 AND ISNULL(@SerialAfter, N'') = ISNULL(@SerialBefore, N'') THEN N'PASS' ELSE N'FAIL' END;

/* 4c a signed report keeps its type; re-sending it is fine */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'K', RemarksLockedDate = SYSUTCDATETIME()
    WHERE OrderDetailId = @OdId AND OrderDetailsItemId = @ItemId;
    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N'K', @VisualCheck = N'MBA-1038 test';
    INSERT @Out SELECT N'4 save', N'signed report: re-sending its own type is accepted', N'accepted', N'accepted', N'PASS';
    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N'J';
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'signed report: changing K to J is refused', N'refused',
       IIF(@Err LIKE N'The report is signed; its thermocouple type%', N'refused', ISNULL(LEFT(@Err, 40), N'accepted')),
       CASE WHEN @Err LIKE N'The report is signed; its thermocouple type%' THEN N'PASS' ELSE N'FAIL' END;

SET @Err = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'K', RemarksLockedDate = SYSUTCDATETIME()
    WHERE OrderDetailId = @OdId AND OrderDetailsItemId = @ItemId;
    INSERT @Ret EXEC dbo.AssignProductIdentificationData @UserEmail = @Email, @OrderDetailId = @OdId,
         @OrderDetailsItemId = @ItemId, @ThermocoupleType = N'';
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'signed report: clearing the type is refused', N'refused',
       IIF(@Err LIKE N'The report is signed; its thermocouple type%', N'refused', ISNULL(LEFT(@Err, 40), N'accepted')),
       CASE WHEN @Err LIKE N'The report is signed; its thermocouple type%' THEN N'PASS' ELSE N'FAIL' END;

/* 4d direct writes */
SET @Err = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'Q' WHERE OrderDetailsItemId = @ItemId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'a direct write of an unknown type is refused by the foreign key', N'an error',
       ISNULL(LEFT(@Err, 40), N'accepted'), CASE WHEN @Err IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

SET @Err = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'k' WHERE OrderDetailsItemId = @ItemId;
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'a direct write of lowercase k is refused (binary check)', N'an error',
       ISNULL(LEFT(@Err, 40), N'accepted'), CASE WHEN @Err IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

SET @Err = NULL;
BEGIN TRY
    BEGIN TRANSACTION;
    INSERT dbo.ThermocoupleTypes (Code, AstmTable, SupportedMinC, SupportedMaxC) VALUES ('n', N'x', 0, 1);
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    SET @Err = ERROR_MESSAGE();
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
END CATCH;
INSERT @Out SELECT N'4 save', N'a lowercase type code is refused by ThermocoupleTypes', N'an error',
       ISNULL(LEFT(@Err, 40), N'accepted'), CASE WHEN @Err IS NOT NULL THEN N'PASS' ELSE N'FAIL' END;

/* ---- 5 previous calibration's type -------------------------------------------------------- */
/* two live lines of one customer with one serial: the older one gets a type, the newer asks */
DECLARE @Old INT, @New INT, @Serial NVARCHAR(200);
SELECT TOP (1) @Serial = LTRIM(RTRIM(i.SerialNumber))
FROM dbo.OrderDetailsItems AS i
JOIN dbo.OrderDetails AS od ON od.OrderDetailId = i.OrderDetailId
JOIN dbo.OrderWorkPlans AS wp ON wp.OrderWorkPlanId = od.OrderWorkPlanId
WHERE i.IsDeleted = 0 AND ISNULL(i.IsCancelled, 0) = 0 AND NULLIF(LTRIM(RTRIM(i.SerialNumber)), N'') IS NOT NULL
  AND (SELECT COUNT(*) FROM dbo.OrderDetailsItems AS x WHERE x.OrderDetailsItemId = i.OrderDetailsItemId) = 1
GROUP BY LTRIM(RTRIM(i.SerialNumber))
HAVING COUNT(DISTINCT wp.CustomerId) = 1 AND COUNT(*) = 2 AND MAX(CAST(ISNULL(i.ThermocoupleType, '') AS NVARCHAR(1))) = N''
ORDER BY LTRIM(RTRIM(i.SerialNumber));

SELECT @Old = MIN(OrderDetailsItemId), @New = MAX(OrderDetailsItemId)
FROM dbo.OrderDetailsItems
WHERE IsDeleted = 0 AND LTRIM(RTRIM(SerialNumber)) = @Serial;

DROP TABLE IF EXISTS #Prev;
CREATE TABLE #Prev (ThermocoupleType CHAR(1), SourceOrderDetailsItemId INT, SourceReportNumber NVARCHAR(200),
                    SourceCalibrationDate DATETIME2);

BEGIN TRANSACTION;
    UPDATE dbo.OrderDetailsItems SET ActualCalibrationDate = '2025-01-10' WHERE OrderDetailsItemId = @Old;
    UPDATE dbo.OrderDetailsItems SET ActualCalibrationDate = '2026-01-10' WHERE OrderDetailsItemId = @New;

    INSERT #Prev EXEC dbo.GetPreviousThermocoupleType @OrderDetailsItemId = @New;
    INSERT @Out SELECT N'5 previous', N'no earlier line has a type: no rows', N'0',
           CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
    FROM #Prev;

    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'J' WHERE OrderDetailsItemId = @Old;
    DELETE #Prev;
    INSERT #Prev EXEC dbo.GetPreviousThermocoupleType @OrderDetailsItemId = @New;
    INSERT @Out SELECT N'5 previous', N'the same sensor''s earlier line has J: J is offered', CONCAT(N'J from ', @Old),
           CONCAT(ISNULL(MAX(ThermocoupleType), N'-'), N' from ', ISNULL(MAX(SourceOrderDetailsItemId), 0)),
           CASE WHEN COUNT(*) = 1 AND MAX(ThermocoupleType) = 'J' AND MAX(SourceOrderDetailsItemId) = @Old
                THEN N'PASS' ELSE N'FAIL' END
    FROM #Prev;

    /* the other way round: the line calibrated later is not offered to the earlier one */
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = NULL WHERE OrderDetailsItemId = @Old;
    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'E' WHERE OrderDetailsItemId = @New;
    DELETE #Prev;
    INSERT #Prev EXEC dbo.GetPreviousThermocoupleType @OrderDetailsItemId = @Old;
    INSERT @Out SELECT N'5 previous', N'a line calibrated after this one is not offered', N'0',
           CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
    FROM #Prev;

    UPDATE dbo.OrderDetailsItems SET ThermocoupleType = 'T' WHERE OrderDetailsItemId = @Old;
    DELETE #Prev;
    INSERT #Prev EXEC dbo.GetPreviousThermocoupleType @OrderDetailsItemId = @Old;
    INSERT @Out SELECT N'5 previous', N'a line that has its own type is offered nothing', N'0',
           CAST(COUNT(*) AS NVARCHAR(10)), CASE WHEN COUNT(*) = 0 THEN N'PASS' ELSE N'FAIL' END
    FROM #Prev;
ROLLBACK TRANSACTION;

/* ============================================================================================= */
SELECT Section, Test, Expected, Actual, Result FROM @Out ORDER BY Seq;

DECLARE @Fail INT = (SELECT COUNT(*) FROM @Out WHERE Result LIKE N'FAIL%');
SELECT Summary = CASE WHEN @Fail = 0 THEN N'ALL PASS' ELSE CAST(@Fail AS NVARCHAR(10)) + N' FAILING' END,
       Cases   = (SELECT COUNT(*) FROM @Out),
       Item    = @ItemId, PreviousPair = CONCAT(@Old, N' -> ', @New);
