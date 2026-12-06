/*
    dbo.fnDeviceCorrection1D                                                             MBA-950
    ---------------------------------------------------------------------------------------------
    The deviation of one-axis certificate @DeviceCorrectionSetId at @Reading: piecewise-linear
    between the neighbouring points, the end segment's line continued beyond the first or last
    point. Called through dbo.fnDeviceCorrection, which picks the set.

    The same answers as dbo.fnMasterValueAfterCorrection gave over the old range table, by
    construction: a range was a straight line from its Value1 to its Value2, the points are those
    ends, and every range met the next (MBA-950 migration, measured on PROD). At a point where two
    segments meet, the upper segment is used, as the old function preferred the range starting
    there; the two agree at that point anyway.

    Output (one row, none when the set has no points or @Reading is NULL)
    ------
    Deviation       FLOAT, at full precision
    OutOfRange      1 when @Reading is below the lowest or above the highest point
    Extrapolated    the same here: a one-axis certificate has no gaps, so a reading is inside a
                    segment exactly when it is inside the certificate
    CertificateTop  the highest point's reference
    LowestPoint     the lowest point's reference
    PointCount
    Method          'segment' | 'single' (one point: its deviation everywhere)

    Inline, unlike the two-axis function, because the read procedures call it once per row.
*/
CREATE OR ALTER FUNCTION dbo.fnDeviceCorrection1D
(
    @DeviceCorrectionSetId INT,
    @Reading               DECIMAL(18,6)
)
RETURNS TABLE
AS
RETURN
(
    WITH P AS
    (
        SELECT r = CAST(p.Reference AS FLOAT),
               d = CAST(p.Deviation AS FLOAT),
               K = ROW_NUMBER() OVER (ORDER BY p.Reference)
        FROM dbo.DeviceCorrectionPoints AS p
        WHERE p.DeviceCorrectionSetId = @DeviceCorrectionSetId
          AND @Reading IS NOT NULL
    ),
    S AS
    (
        SELECT MinR = MIN(r), MaxR = MAX(r), N = COUNT(*),
               /* the last point at or below the reading; NULL when the reading is below them all */
               K0 = MAX(CASE WHEN r <= CAST(@Reading AS FLOAT) THEN K END)
        FROM P
    )
    SELECT Deviation      = CASE WHEN b.K IS NULL THEN a.d
                                 ELSE a.d + (b.d - a.d) * (CAST(@Reading AS FLOAT) - a.r) / (b.r - a.r) END,
           OutOfRange     = CAST(CASE WHEN CAST(@Reading AS FLOAT) < s.MinR
                                        OR CAST(@Reading AS FLOAT) > s.MaxR THEN 1 ELSE 0 END AS BIT),
           Extrapolated   = CAST(CASE WHEN CAST(@Reading AS FLOAT) < s.MinR
                                        OR CAST(@Reading AS FLOAT) > s.MaxR THEN 1 ELSE 0 END AS BIT),
           CertificateTop = s.MaxR,
           LowestPoint    = s.MinR,
           PointCount     = s.N,
           Method         = CAST(CASE WHEN s.N = 1 THEN N'single' ELSE N'segment' END AS NVARCHAR(20))
    FROM S AS s
    /* the segment: starts at K0, but never past the second-to-last point, and the first segment
       when the reading is below the certificate */
    CROSS APPLY (SELECT I = CASE WHEN s.N = 1 OR s.K0 IS NULL THEN 1
                                 WHEN s.K0 >= s.N THEN s.N - 1
                                 ELSE s.K0 END) AS i
    JOIN P AS a ON a.K = i.I
    LEFT JOIN P AS b ON b.K = i.I + 1
    WHERE s.N > 0
);
GO
