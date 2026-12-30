SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
/*
    MBA-1060: attach new corrections to the ACTIVE device only.

    The corrections sync (SSIS package MeasurmentDevicesSyncToAWS, which runs this procedure)
    joined the staging rows to dbo.MeasurementDevices on MabaID alone. Every row sharing a MabaID
    therefore got its own copy of each new correction: that is how 21-242 (19 rows), 21-260 (182)
    and 21-401 (9) came to carry identical certificates on 3-4 copies on PROD. Once the extra
    copies are retired (database/data/Retire-DuplicateMeasurementDevices.sql), the same join would
    keep feeding new corrections onto retired rows.

    Change: the corrections INSERT attaches each staging row to ONE device: the active one, or,
    when the MabaID has only retired rows, the lowest retired one. That way the row stays findable
    (the retire script's stranded-certificate step can move it), instead of landing with
    MeasurementDevicesId NULL, where the SourceId dedupe would never insert it again. A MabaID no
    row has gets NULL, as before. With duplicates still active it also stops inserting one copy
    per row. The MeasurementId update above it is left as it was: it writes the same value to
    every copy.
    Otherwise this is the definition deployed on PROD and STAGE (identical on both, 2026-11-26).

    MBA-950: also writes the new certificates into dbo.DeviceCorrectionSets /
    dbo.DeviceCorrectionPoints, which every reader now uses (block at the end).

    MBA-1019: a temperature/humidity device is one record now (30-1000, Temperature and Humidity
    ranges), but MABA 2000 keeps sending its certificates as 30-1000-1 / 30-1000-2. Both device
    lookups resolve the number through dbo.fnDeviceForMabaId: an active device with exactly that
    number, else the merged device whose range came from it, else (as before) the lowest retired
    record. The quantity is still the staging row's own (ShortNameEn), so a %RH certificate of
    30-1000-2 becomes 30-1000's humidity certificate. The MeasurementId update skips devices with
    ranges: a merged device's quantity is °C by design (the station's certificate) and must not
    flip to whichever certificate arrived last.
*/
CREATE OR ALTER PROCEDURE [stg].[MergeMeasurementDevicesCorrection]
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 25/12/2025
-- Description:	
-- JiraLink: 
-- =============================================
AS
BEGIN

SET NOCOUNT ON;

/*  MBA-950: ONE transaction for every write below (PR #82 review). The INSERT into the old table
    moves the SSIS watermark (MAX(CreatedDate), see the block at the end); if it committed while
    the new tables' block failed, the package would never resend those rows and the certificate
    would exist only in the archive that no reader uses. Now a failure rolls everything back, the
    watermark stays, and the next hourly run brings the same rows again. */
SET XACT_ABORT ON;
BEGIN TRANSACTION;

INSERT INTO [dbo].[Measurements]
           ([NameEn]
           ,[NameHe]
           ,[NoteEn]
           ,[NoteHe]
           ,[MainCategoryId]
           ,[IsDeleted]
           ,[UpdateUserID]
)
SELECT DISTINCT
 stg.ShortNameEn	
,stg.ShortNameHe	
,stg.MeasurementNameEn	
,stg.MeasurementNameHe	
,mc.ID
,0
,0
FROM [stg].[stg_MeasurementDevicesCorrections] as stg
JOIN [dbo].[MainCategories] as mc ON
        CASE stg.DepartmentHeb
            WHEN N'אלקטרוניקה' THEN N'אלקטרוניקה'
            WHEN N'טמפרטורה' THEN N'טמפרטורה ולחות'
            WHEN N'אורך וזווית' THEN N'אורך וזווית' 
            WHEN N'מסה' THEN N'מסה' 
        END = mc.MainCategoryName
LEFT JOIN [dbo].[Measurements] as dest ON dest.[NameEn] = stg.ShortNameEn
WHERE dest.[NameEn] IS NULL

;WITH cte
as
(
SELECT DISTINCT
stg.MabaID,
m.ID as MeasurementId
FROM [stg].[stg_MeasurementDevicesCorrections] as stg
JOIN [dbo].[Measurements] as m ON m.[NameEn] = stg.ShortNameEn
)
UPDATE md
SET MeasurementId = c.MeasurementId
FROM dbo.MeasurementDevices as md
JOIN cte as c ON md.MabaID = c.MabaID 
WHERE COALESCE(md.MeasurementId,0) <> COALESCE(c.MeasurementId,0)
  AND NOT EXISTS (SELECT 1 FROM dbo.MeasurementDeviceRanges as r WHERE r.MeasurementDevicesId = md.ID AND r.IsDeleted = 0)


INSERT INTO [dbo].[MeasurementDevicesCorrections]
           ([Value1]
           ,[Value2]
           ,[MeasurementDevicesId]
           ,[MeasurementId]
           ,[CorVersion]
           ,[MainCategoryId]
           ,[Equation]
           ,[CreatedDate]
           ,[IsDeleted]
           ,[UpdateUserID]
           ,[MeasurementDevicesCorrectionsSourceId]
           ,[Deviation])
SELECT 
 stg.RangeStart as [Value1]
,stg.RangeStop as [Value2]
,md.ID as [MeasurementDevicesId]
,m.ID as [MeasurementId]
,stg.CorVersion as [CorVersion]
,mc.ID as [MainCategoryId]
,stg.Value as [Equation]
,stg.DateAdded as [CreatedDate]
,0 as [IsDeleted]
,0 as [UpdateUserID]
,stg.[MeasurementDevicesCorrectionsSourceId]
,stg.[Deviation]
FROM [stg].[stg_MeasurementDevicesCorrections] as stg
JOIN [dbo].[MainCategories] as mc ON
        CASE stg.DepartmentHeb
            WHEN N'אלקטרוניקה' THEN N'אלקטרוניקה'
            WHEN N'טמפרטורה' THEN N'טמפרטורה ולחות'
            WHEN N'אורך וזווית' THEN N'אורך וזווית' 
            WHEN N'מסה' THEN N'מסה' 
        END = mc.MainCategoryName
JOIN [dbo].[Measurements] as m ON m.[NameEn] = stg.ShortNameEn
OUTER APPLY (SELECT TOP (1) x.[ID] FROM (
                 SELECT [ID] = f.MeasurementDevicesId, Pri = 0 FROM dbo.fnDeviceForMabaId(stg.MabaID) as f
                 UNION ALL
                 SELECT d.[ID], 1 FROM [dbo].[MeasurementDevices] as d
                 WHERE d.MabaID = stg.MabaID AND d.IsDeleted = 1) as x
             ORDER BY x.Pri, x.[ID]) as md
LEFT JOIN [dbo].[MeasurementDevicesCorrections] as dest ON stg.[MeasurementDevicesCorrectionsSourceId] = dest.[MeasurementDevicesCorrectionsSourceId]
WHERE dest.[MeasurementDevicesCorrectionsSourceId] IS NULL


UPDATE mdc
SET MeasurementDevicesId = md.ID
FROM [dbo].[MeasurementDevicesCorrections] as mdc
JOIN [dbo].[MeasurementDevices] as md  ON md.ID = mdc.MeasurementDevicesId
WHERE COALESCE(mdc.MeasurementDevicesId,0) <> COALESCE(md.ID,0)


/*  MBA-950: the same staging rows into the generic correction tables, which every reader now
    uses. Each MABA 2000 version of one quantity becomes one certificate (dbo.DeviceCorrectionSets,
    Interpolation1D, SourceSystem 'MABA2000', SourceCorVersion = MABA 2000's version), and each
    range its points: the start of every range, and the end of a range that no other range of the
    certificate starts inside or at (the top one, or one before a gap) - the same rule as
    database/data/Migrate-DeviceCorrections.sql. The deviation at a point is the range's own
    equation evaluated there.

    The old table above MUST keep being written: the SSIS package reads it as its watermark.
    MBA-1020: for the same reason its CreatedDate stays kyulan's DateAdded in kyulan's local time -
    it is the package's watermark, compared with kyulan values, not a moment of ours. Every other
    stamp here is UTC; DeviceCorrectionSets.CreatedDate gets DateAdded converted to UTC.
    Query Store on PROD (2026-12-02, 310 hourly runs) shows the package's own statement
        SELECT @CreatedDate = COALESCE((SELECT MAX(CreatedDate) FROM [dbo].[MeasurementDevicesCorrections]),'1900-01-01')
    and it sends only MABA 2000 rows newer than that. Dropping or emptying the table would make it
    resend everything; freezing it would make it resend the same rows every hour. To retire the
    table, either change that statement in the package, or replace the table with a view of the
    same name whose CreatedDate comes from the MABA2000 certificates in dbo.DeviceCorrectionSets,
    and remove the INSERT above in the same change.

    Idempotent: a range whose SourceId is already a point's SourceRowId is skipped. A certificate
    that arrives in two runs gets its later ranges appended to the set created by the first.
    A new certificate's CorVersion is the device's highest + 1, so it is the current one for its
    quantity even if a certificate was saved in the app in between.  */
DROP TABLE IF EXISTS #NewRng;
SELECT Dev  = md.ID,
       Qty  = m.ID,
       SrcVer = stg.CorVersion,
       V1 = CAST(stg.RangeStart AS DECIMAL(18,6)),
       V2 = CAST(stg.RangeStop AS DECIMAL(18,6)),
       e.Coef, e.Const,
       MainCategoryId = mc.ID,
       stg.DateAdded,
       SourceId = stg.[MeasurementDevicesCorrectionsSourceId]
INTO #NewRng
FROM [stg].[stg_MeasurementDevicesCorrections] as stg
JOIN [dbo].[MainCategories] as mc ON
        CASE stg.DepartmentHeb
            WHEN N'אלקטרוניקה' THEN N'אלקטרוניקה'
            WHEN N'טמפרטורה' THEN N'טמפרטורה ולחות'
            WHEN N'אורך וזווית' THEN N'אורך וזווית'
            WHEN N'מסה' THEN N'מסה'
        END = mc.MainCategoryName
JOIN [dbo].[Measurements] as m ON m.[NameEn] = stg.ShortNameEn
CROSS APPLY (SELECT TOP (1) x.[ID] FROM (
                 SELECT [ID] = f.MeasurementDevicesId, Pri = 0 FROM dbo.fnDeviceForMabaId(stg.MabaID) as f
                 UNION ALL
                 SELECT d.[ID], 1 FROM [dbo].[MeasurementDevices] as d
                 WHERE d.MabaID = stg.MabaID AND d.IsDeleted = 1) as x
             ORDER BY x.Pri, x.[ID]) as md
CROSS APPLY dbo.fnParseCorrectionEquation(stg.Value) as e
WHERE e.Coef IS NOT NULL AND e.Const IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM [dbo].[DeviceCorrectionPoints] as p
                  WHERE p.SourceRowId = stg.[MeasurementDevicesCorrectionsSourceId]);

IF EXISTS (SELECT 1 FROM #NewRng)
BEGIN
    /* one certificate per device, quantity and MABA 2000 version not seen before. A retired one
       counts as seen (IsDeleted not tested): the later ranges of a certificate retired below must
       join it, not start a live copy. */
    DECLARE @Created TABLE (DeviceCorrectionSetId INT, Dev INT, Qty INT, SrcVer INT);
    INSERT [dbo].[DeviceCorrectionSets]
          (MeasurementDevicesId, MeasurementId, CorrectionMethodId, CorVersion, SourceSystem,
           SourceCorVersion, MainCategoryId, UpdateUserID, CreatedDate, IsDeleted)
    OUTPUT inserted.DeviceCorrectionSetId, inserted.MeasurementDevicesId, inserted.MeasurementId,
           inserted.SourceCorVersion INTO @Created
    SELECT g.Dev, g.Qty, 1,
           /* MABA 2000's own number, as the migration kept it, unless the device already has that
              number or a higher one (a certificate saved in the app took it): then the next free
              one. Two new certificates of one device in one run take consecutive versions. */
           CASE WHEN g.SrcVer > ISNULL(t.Top1, 0) + ROW_NUMBER() OVER (PARTITION BY g.Dev ORDER BY g.SrcVer, g.Qty) - 1
                THEN g.SrcVer
                ELSE ISNULL(t.Top1, 0) + ROW_NUMBER() OVER (PARTITION BY g.Dev ORDER BY g.SrcVer, g.Qty) END,
           N'MABA2000', g.SrcVer, g.MainCategoryId, 0, ISNULL(dbo.fnIsraelToUtc(g.DateAdded), SYSUTCDATETIME()), 0  /* MBA-1020: kyulan's local DateAdded as a UTC moment */
    FROM (SELECT Dev, Qty, SrcVer, MainCategoryId = MAX(MainCategoryId), DateAdded = MIN(DateAdded)
          FROM #NewRng GROUP BY Dev, Qty, SrcVer) as g
    OUTER APPLY (SELECT Top1 = MAX(s.CorVersion) FROM [dbo].[DeviceCorrectionSets] as s WITH (UPDLOCK, HOLDLOCK)
                 WHERE s.MeasurementDevicesId = g.Dev AND s.IsDeleted = 0) as t
    WHERE NOT EXISTS (SELECT 1 FROM [dbo].[DeviceCorrectionSets] as s
                      WHERE s.SourceSystem = N'MABA2000' AND s.MeasurementDevicesId = g.Dev
                        AND s.MeasurementId = g.Qty AND s.SourceCorVersion = g.SrcVer);

    DROP TABLE IF EXISTS #Target;
    SELECT DISTINCT r.Dev, r.Qty, r.SrcVer,
           SetId = (SELECT TOP (1) s.DeviceCorrectionSetId FROM [dbo].[DeviceCorrectionSets] as s
                    WHERE s.SourceSystem = N'MABA2000' AND s.MeasurementDevicesId = r.Dev
                      AND s.MeasurementId = r.Qty AND s.SourceCorVersion = r.SrcVer
                    ORDER BY s.IsDeleted, s.DeviceCorrectionSetId DESC)
    INTO #Target
    FROM #NewRng as r;

    /* a range whose start is already there as the end of the range below it (the certificate
       arrived in two runs): mark that point as this range's, so the range counts as copied */
    UPDATE p SET SourceRowId = r.SourceId
    FROM [dbo].[DeviceCorrectionPoints] as p
    JOIN #Target as t ON t.SetId = p.DeviceCorrectionSetId
    JOIN #NewRng as r ON r.Dev = t.Dev AND r.Qty = t.Qty AND r.SrcVer = t.SrcVer AND r.V1 = p.Reference
    WHERE p.SourceRowId IS NULL AND p.ConditionValue IS NULL;

    /* the start of every range, then the end of a range nothing starts inside or at. One point per
       (set, reference) over BOTH halves: a repeated range (same Value1 and Value2) gives its start
       twice and its end twice, and the unique index takes only one (PR #82 review). A start wins
       over an end, the lowest source row over a later one, as the migration keeps the lowest ID. */
    INSERT [dbo].[DeviceCorrectionPoints] (DeviceCorrectionSetId, Reference, Reading, SourceRowId)
    SELECT x.SetId, x.Ref, x.Ref + x.Dev6, x.SourceRowId
    FROM (
        SELECT u.*, Rn = ROW_NUMBER() OVER (PARTITION BY u.SetId, u.Ref
                                            ORDER BY CASE WHEN u.SourceRowId IS NULL THEN 1 ELSE 0 END,
                                                     u.SourceRowId, u.EndOf)
        FROM (
            SELECT t.SetId, Ref = r.V1, Dev6 = CAST(r.Coef * CAST(r.V1 AS FLOAT) + r.Const AS DECIMAL(18,6)),
                   SourceRowId = r.SourceId, EndOf = CAST(NULL AS INT)
            FROM #NewRng as r
            JOIN #Target as t ON t.Dev = r.Dev AND t.Qty = r.Qty AND t.SrcVer = r.SrcVer
            UNION ALL
            SELECT t.SetId, r.V2, CAST(r.Coef * CAST(r.V2 AS FLOAT) + r.Const AS DECIMAL(18,6)), NULL, r.SourceId
            FROM #NewRng as r
            JOIN #Target as t ON t.Dev = r.Dev AND t.Qty = r.Qty AND t.SrcVer = r.SrcVer
            WHERE r.V2 > r.V1
              AND NOT EXISTS (SELECT 1 FROM #NewRng as h
                              WHERE h.Dev = r.Dev AND h.Qty = r.Qty AND h.SrcVer = r.SrcVer
                                AND h.V1 > r.V1 AND h.V1 <= r.V2)
        ) as u
    ) as x
    WHERE x.Rn = 1
      AND NOT EXISTS (SELECT 1 FROM [dbo].[DeviceCorrectionPoints] as p
                      WHERE p.DeviceCorrectionSetId = x.SetId AND p.ConditionValue IS NULL AND p.Reference = x.Ref);

    /* a %RH certificate that goes below 0 is a temperature certificate saved as humidity: Nofar
       confirmed all three found so far (MBA-950, 38555/38559), and that humidity is never
       compensated by temperature alone. Kept, but retired, as the migration does. */
    DECLARE @RhId INT = (SELECT TOP (1) ID FROM [dbo].[Measurements] WHERE LTRIM(RTRIM(NameEn)) = N'%RH' ORDER BY ID);
    UPDATE s SET IsDeleted = 1,
                 Note = LEFT(CONCAT(N'MBA-950 sync: temperature values saved as percent RH (range below 0), see MBA-950 comment 38555',
                                    CASE WHEN s.Note IS NOT NULL THEN N' | ' END, s.Note), 500)
    FROM [dbo].[DeviceCorrectionSets] as s
    WHERE s.DeviceCorrectionSetId IN (SELECT SetId FROM #Target)
      AND s.MeasurementId = @RhId AND s.CorrectionMethodId = 1 AND s.IsDeleted = 0
      AND EXISTS (SELECT 1 FROM [dbo].[DeviceCorrectionPoints] as p
                  WHERE p.DeviceCorrectionSetId = s.DeviceCorrectionSetId AND p.Reference < 0);
END

COMMIT TRANSACTION;

END

