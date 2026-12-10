/*
    dbo.fnDeviceCorrection2D                                                             MBA-950
    ---------------------------------------------------------------------------------------------
    The deviation of two-axis certificate @DeviceCorrectionSetId at (@Condition, @Reading), e.g. a
    humidity reading at the master's compensated temperature. Called through
    dbo.fnDeviceCorrection, which picks the set.

    What the lab defined (Nofar, MBA-950, 38472): humidity compensation depends strongly on
    temperature; the temperature input is the master's temperature after its own compensation;
    the deviation comes from "triple interpolation" over the triangle of certificate points around
    the reading, as the legacy Hydra code did (CalibrationRepository.CalcDeviationForTemperatureAndHumidity).

    The arithmetic is dbo.fnHumidityAfterCorrection's points branch, moved here unchanged except
    that it reads dbo.DeviceCorrectionPoints (ConditionValue = temperature, Reference = humidity):
      triangle  Every triple of points that encloses an area is a candidate; the query point gets
                barycentric weights l1, l2, l3 in each and is inside when all three are >= 0. Of
                those, the one whose corners are collectively nearest wins (the C#'s rule), and
                deviation = l1*d1 + l2*d2 + l3*d3. Outside every triangle, the nearest triangle's
                plane is continued (Extrapolated = 1). The legacy C# instead adds four invented
                corner points at 0 and 100 %RH; which of the two the lab wants outside the points
                is open with Nofar (38476 B).
      line      Collinear points enclose no triangle. The common case is a certificate taken at a
                single condition value: piecewise-linear along the reference, and the condition
                cannot change the answer. The query is projected onto the line.
      single    One point: its deviation everywhere.

    Without @Condition a condition-dependent answer is not given: Method 'needs-condition' and
    Deviation NULL. A certificate taken at a single condition value does not need one.

    Output (one row; none when the set has no points or @Reading is NULL)
    ------
    Deviation, OutOfRange, Extrapolated, CertificateTop (highest reference), LowestPoint,
    PointCount, Method ('triangle' | 'line' | 'single' | 'needs-condition'),
    ConditionUsed   @Condition as passed in, or NULL when none was

    OutOfRange is 1 when the reading is outside the certificate's reference span, or - when the
    certificate spans condition values at all - the condition is outside that span.
*/
CREATE OR ALTER FUNCTION dbo.fnDeviceCorrection2D
(
    @DeviceCorrectionSetId INT,
    @Reading               DECIMAL(18,6),
    @Condition             DECIMAL(18,6)
)
RETURNS @R TABLE
(
    Deviation      FLOAT         NULL,
    OutOfRange     BIT           NULL,
    Extrapolated   BIT           NULL,
    CertificateTop FLOAT         NULL,
    LowestPoint    FLOAT         NULL,
    PointCount     INT           NULL,
    Method         NVARCHAR(20)  NOT NULL,
    ConditionUsed  DECIMAL(18,6) NULL
)
AS
BEGIN
    IF @DeviceCorrectionSetId IS NULL OR @Reading IS NULL RETURN;

    DECLARE @Eps FLOAT = 1e-9;
    DECLARE @qH FLOAT = @Reading, @qT FLOAT = @Condition;

    DECLARE @P TABLE (Seq INT PRIMARY KEY, T FLOAT NOT NULL, H FLOAT NOT NULL, D FLOAT NOT NULL);
    INSERT @P (Seq, T, H, D)
    SELECT ROW_NUMBER() OVER (ORDER BY ConditionValue, Reference), ConditionValue, Reference, Deviation
    FROM dbo.DeviceCorrectionPoints
    WHERE DeviceCorrectionSetId = @DeviceCorrectionSetId AND ConditionValue IS NOT NULL;

    DECLARE @N INT, @MinT FLOAT, @MaxT FLOAT, @MinH FLOAT, @MaxH FLOAT;
    SELECT @N = COUNT(*), @MinT = MIN(T), @MaxT = MAX(T), @MinH = MIN(H), @MaxH = MAX(H) FROM @P;
    IF @N = 0 RETURN;

    /* one condition value on the whole certificate: the condition cannot change the answer */
    IF @qT IS NULL AND @MaxT - @MinT < @Eps SET @qT = @MinT;

    IF @qT IS NULL
    BEGIN
        INSERT @R (CertificateTop, LowestPoint, PointCount, Method)
        VALUES (@MaxH, @MinH, @N, N'needs-condition');
        RETURN;
    END;

    DECLARE @Dev FLOAT, @Extrap BIT, @Method NVARCHAR(20);

    IF @N = 1
        SELECT @Dev = D, @Method = N'single',
               @Extrap = CASE WHEN ABS(T - @qT) < @Eps AND ABS(H - @qH) < @Eps THEN 0 ELSE 1 END
        FROM @P;
    ELSE
    BEGIN
        /* every triangle with an area; containing ones first, then by nearness of corners */
        SELECT TOP (1)
               @Dev    = w.l1 * a.D + w.l2 * b.D + (1 - w.l1 - w.l2) * c.D,
               @Extrap = CASE WHEN k.Inside = 1 THEN 0 ELSE 1 END,
               @Method = N'triangle'
        FROM @P AS a
        JOIN @P AS b ON b.Seq > a.Seq
        JOIN @P AS c ON c.Seq > b.Seq
        CROSS APPLY (SELECT Den = (b.H - c.H) * (a.T - c.T) + (c.T - b.T) * (a.H - c.H)) AS g
        CROSS APPLY (SELECT l1 = ((b.H - c.H) * (@qT - c.T) + (c.T - b.T) * (@qH - c.H)) / NULLIF(g.Den, 0),
                            l2 = ((c.H - a.H) * (@qT - c.T) + (a.T - c.T) * (@qH - c.H)) / NULLIF(g.Den, 0)) AS w
        CROSS APPLY (SELECT Inside = CASE WHEN w.l1 >= -@Eps AND w.l2 >= -@Eps AND 1 - w.l1 - w.l2 >= -@Eps
                                          THEN 1 ELSE 0 END,
                            Dist = SQRT(SQUARE(a.T - @qT) + SQUARE(a.H - @qH))
                                 + SQRT(SQUARE(b.T - @qT) + SQUARE(b.H - @qH))
                                 + SQRT(SQUARE(c.T - @qT) + SQUARE(c.H - @qH))) AS k
        WHERE ABS(g.Den) > @Eps
        ORDER BY k.Inside DESC, k.Dist, a.Seq, b.Seq, c.Seq;

        /* no triangle: the points lie on one line - piecewise-linear along it */
        IF @Method IS NULL
        BEGIN
            DECLARE @T0 FLOAT, @H0 FLOAT, @Dx FLOAT, @Dy FLOAT, @Len FLOAT;
            SELECT @T0 = T, @H0 = H FROM @P WHERE Seq = 1;
            SELECT TOP (1) @Dx = T - @T0, @Dy = H - @H0 FROM @P
            ORDER BY SQUARE(T - @T0) + SQUARE(H - @H0) DESC;
            SET @Len = SQRT(@Dx * @Dx + @Dy * @Dy);

            DECLARE @L TABLE (K INT PRIMARY KEY, S FLOAT NOT NULL, D FLOAT NOT NULL);
            INSERT @L (K, S, D)
            SELECT ROW_NUMBER() OVER (ORDER BY x.S), x.S, p.D
            FROM @P AS p
            CROSS APPLY (SELECT S = ((p.T - @T0) * @Dx + (p.H - @H0) * @Dy) / @Len) AS x;

            DECLARE @Sq FLOAT = ((@qT - @T0) * @Dx + (@qH - @H0) * @Dy) / @Len;
            DECLARE @Last INT = (SELECT MAX(K) FROM @L);
            DECLARE @I INT = (SELECT MAX(K) FROM @L WHERE S <= @Sq);
            SET @I = CASE WHEN @I IS NULL THEN 1 WHEN @I >= @Last THEN @Last - 1 ELSE @I END;

            SELECT @Dev = a.D + (b.D - a.D) * (@Sq - a.S) / (b.S - a.S)
            FROM @L AS a JOIN @L AS b ON b.K = a.K + 1
            WHERE a.K = @I;

            SET @Extrap = CASE WHEN @Sq < (SELECT MIN(S) FROM @L) - @Eps
                                 OR @Sq > (SELECT MAX(S) FROM @L) + @Eps THEN 1 ELSE 0 END;
            SET @Method = N'line';
        END;
    END;

    INSERT @R (Deviation, OutOfRange, Extrapolated, CertificateTop, LowestPoint, PointCount, Method, ConditionUsed)
    VALUES (@Dev,
            CAST(CASE WHEN @qH < @MinH - @Eps OR @qH > @MaxH + @Eps THEN 1
                      WHEN @MaxT - @MinT >= @Eps AND (@qT < @MinT - @Eps OR @qT > @MaxT + @Eps) THEN 1
                      ELSE 0 END AS BIT),
            @Extrap, @MaxH, @MinH, @N, @Method,
            /* what was passed in, never the certificate's own condition standing in for it */
            @Condition);
    RETURN;
END;
GO
