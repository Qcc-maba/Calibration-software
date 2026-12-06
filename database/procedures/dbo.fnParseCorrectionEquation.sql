/*
    dbo.fnParseCorrectionEquation                                                        MBA-950
    ---------------------------------------------------------------------------------------------
    Splits a MABA 2000 range equation, e.g. 'x * (0.001101) - 0.745264', into its coefficient and
    its constant, so deviation = Coef * x + Const.

    Lifted unchanged from dbo.fnMasterValueAfterCorrection (MBA-811), where it was checked by
    reconstructing Deviation on all 30,548 live rows with no failures. Both the one-off migration
    to dbo.DeviceCorrectionPoints and the hourly sync (stg.MergeMeasurementDevicesCorrection) need
    it, to turn a range into the deviation at each of its two ends.

    Nine shapes occur: 'x * (N)  + N' and 'x * (N)  - N' (nearly all), the same with spaces or
    brackets missing, a bare constant (no x term), or an x term with no constant. Spaces go first,
    so every shape reduces to one of x*(C)K, x*CK, x*(C), x*C, K, where a glued K carries its own
    sign. With brackets the coefficient ends at the ')'. Without them it ends at the first + or -
    that is not the coefficient's own leading sign, hence the search starting at character 2.

    Coef or Const is NULL when the text does not parse; the caller decides what that means.
*/
CREATE OR ALTER FUNCTION dbo.fnParseCorrectionEquation (@Equation NVARCHAR(600))
RETURNS TABLE
AS
RETURN
(
    SELECT Coef  = TRY_CAST(t.CoefTxt AS FLOAT),
           Const = CASE WHEN t.ConstTxt = '' THEN 0 ELSE TRY_CAST(t.ConstTxt AS FLOAT) END
    FROM (SELECT s = REPLACE(@Equation, ' ', '')) AS a
    CROSS APPLY (SELECT HasX = CASE WHEN LOWER(LEFT(a.s, 2)) = 'x*' THEN 1 ELSE 0 END) AS x
    CROSS APPLY (SELECT r = CASE WHEN x.HasX = 1 THEN SUBSTRING(a.s, 3, LEN(a.s)) ELSE '' END) AS q
    CROSS APPLY (SELECT Paren = CASE WHEN LEFT(q.r, 1) = '(' THEN CHARINDEX(')', q.r) ELSE 0 END) AS b
    CROSS APPLY (SELECT Sign1 = CASE WHEN x.HasX = 0 OR b.Paren > 0 THEN 0
                                     ELSE PATINDEX('%[+-]%', SUBSTRING(q.r, 2, LEN(q.r))) END) AS g
    CROSS APPLY (SELECT CoefTxt  = CASE WHEN x.HasX  = 0 THEN '0'
                                        WHEN b.Paren > 0 THEN SUBSTRING(q.r, 2, b.Paren - 2)
                                        WHEN g.Sign1 > 0 THEN LEFT(q.r, g.Sign1)
                                        ELSE q.r END,
                        ConstTxt = CASE WHEN x.HasX  = 0 THEN a.s
                                        WHEN b.Paren > 0 THEN SUBSTRING(q.r, b.Paren + 1, LEN(q.r))
                                        WHEN g.Sign1 > 0 THEN SUBSTRING(q.r, g.Sign1 + 1, LEN(q.r))
                                        ELSE '' END) AS t
    WHERE @Equation IS NOT NULL
);
GO
