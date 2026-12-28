SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    dbo.CalibrationReportRevision                                                       MBA-1030
    ---------------------------------------------------------------------------------------------
    One row per reissue of a calibration report: the u1, u2, ... of report 2611011/72.

    A customer asks for an update (dbo.CustomerPortalRequest, ReportUpdate), Operations decides
    whose mistake it was (dbo.DecideReportUpdateRequest), and that decision opens a revision here
    for every report in the request. The calibrator corrects the report and issues it again;
    issuing closes the revision. The report row itself (dbo.OrderDetailsItems) keeps the BASE number:
    MbaReportNumber is Priority's (MBA_DOCUMENTS.MBANUM) and the hourly sync rewrites it, so the
    suffix lives here as UpdateLevel and dbo.fnReportNumberWithUpdate builds "2611011/72u1".

    UpdateLevel numbers the reissues of one report: 1 + the highest level already issued, here or in
    dbo.CalibrationReportFile (the Tomax archive already holds u-levels for old reports, e.g.
    2412012-77u2, so a new reissue must not reuse one).

    Status
        Open       being corrected. While a report has an Open revision its calibration results are
                   locked (dbo.ThrowIfReportResultsLocked): only tolerance, serial number, expiry date
                   and report options can change. At most one per report (filtered unique index).
        Issued     the updated report was signed and sent.
        Cancelled  the request was rejected or cancelled after the decision; nothing was reissued.

    The Before* columns are the report as it was when the revision opened: what the calibrator
    changed is "Before* vs the row now", and a cancelled revision puts all of it back - serial
    number, dates, tolerances, status, the remarks lock, each cycle's tolerances (BeforeCycleTolerances,
    JSON by CycleUid) and each sensor-table row's tolerance, serial and report number
    (BeforePointValues, JSON by point id) - so a closed request leaves the issued report as it was
    (dbo.ResolveCustomerPortalRequest).
    BeforeActualCalibrationDate is also what the correction keeps as the calibration date - a reissue
    corrects the report, it does not recalibrate (dbo.GetOrderDetailsDevices returns GETDATE() for
    that column, so the wizard would otherwise save today's date over it).

    Keyed on (OrderDetailId, OrderDetailsItemId), the report row's primary key: OrderDetailsItemId
    alone is not unique (database/CLAUDE.md). No foreign key to OrderDetailsItems, like
    dbo.CalibrationReportFile: Priority's cancelled service calls retire item rows
    (dbo.ReconcileCancelledServiceCalls), and a revision is history that must survive that.
*/
IF OBJECT_ID('dbo.CalibrationReportRevision', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CalibrationReportRevision
    (
        CalibrationReportRevisionId INT IDENTITY(1,1) NOT NULL,

        OrderDetailId        INT           NOT NULL,
        OrderDetailsItemId   INT           NOT NULL,
        UpdateLevel          TINYINT       NOT NULL,

        /* why - the request this reissue answers */
        CustomerPortalRequestId     BIGINT        NULL,
        CustomerPortalRequestItemId BIGINT        NULL,
        Reason                      NVARCHAR(1000) NULL,
        UpdateCause                 NVARCHAR(20)  NULL,   /* 'Lab' | 'Customer' */

        CalibratorId         INT           NOT NULL,      /* who reissues it */
        Status               NVARCHAR(20)  NOT NULL
            CONSTRAINT DF_CalibrationReportRevision_Status DEFAULT (N'Open'),

        /* the report before the correction */
        BaseMbaReportNumber          NVARCHAR(100) NULL,
        BeforeSerialNumber           NVARCHAR(50)  NULL,
        BeforeNextCalibrationDate    DATETIME2(0)  NULL,
        BeforeActualCalibrationDate  DATETIME2(0)  NULL,
        BeforeTolerance              DECIMAL(18,6) NULL,
        BeforeHumidityTolerance      DECIMAL(18,6) NULL,
        BeforeCalibrationStatusId    INT           NULL,
        BeforeRemarksLockedDate      DATETIME2(0)  NULL,
        /* BeforeCalibrationConclusion VARCHAR(2) NULL is added below (MBA-1074) */
        /* [{cycleUid, toleranceValue, toleranceStart, toleranceEnd, secondaryToleranceValue, ...}] */
        BeforeCycleTolerances        NVARCHAR(MAX) NULL,
        /* [{pointId, tolerance, serialNumber, mbaReportNumber}] - the sensor table's rows */
        BeforePointValues            NVARCHAR(MAX) NULL,

        /* lifecycle (UTC) */
        OpenedByUserId       INT           NOT NULL,
        OpenedDate           DATETIME2(3)  NOT NULL
            CONSTRAINT DF_CalibrationReportRevision_OpenedDate DEFAULT (SYSUTCDATETIME()),
        IssuedByUserId       INT           NULL,
        IssuedDate           DATETIME2(3)  NULL,
        IssuedStorageKey     NVARCHAR(400) NULL,
        ClosedDate           DATETIME2(3)  NULL,          /* Issued or Cancelled */

        CONSTRAINT PK_CalibrationReportRevision PRIMARY KEY CLUSTERED (CalibrationReportRevisionId),
        CONSTRAINT CK_CalibrationReportRevision_Status CHECK (Status IN (N'Open', N'Issued', N'Cancelled')),
        CONSTRAINT CK_CalibrationReportRevision_Level CHECK (UpdateLevel >= 1),
        CONSTRAINT CK_CalibrationReportRevision_Cause CHECK (UpdateCause IN (N'Lab', N'Customer'))
    );
END
GO

/* Columns and indexes outside the CREATE block, each under its own check, so a re-run completes a
   table an earlier run left half-built (review of PR #134). */
IF COL_LENGTH('dbo.CalibrationReportRevision', 'BeforeCycleTolerances') IS NULL
    ALTER TABLE dbo.CalibrationReportRevision ADD BeforeCycleTolerances NVARCHAR(MAX) NULL;
GO
IF COL_LENGTH('dbo.CalibrationReportRevision', 'BeforePointValues') IS NULL
    ALTER TABLE dbo.CalibrationReportRevision ADD BeforePointValues NVARCHAR(MAX) NULL;
GO

/* MBA-1074: the report's verdict (OrderDetailsItems.CalibrationConclusion) as issued, so a cancelled
   correction puts it back like the status and the lock, and the portal shows it while a correction is
   open (dbo.fnCalibrationConclusion) */
IF COL_LENGTH('dbo.CalibrationReportRevision', 'BeforeCalibrationConclusion') IS NULL
    ALTER TABLE dbo.CalibrationReportRevision ADD BeforeCalibrationConclusion VARCHAR(2) NULL;
GO

/* MBA-1030 part 3: the calibrator's Send of the update - a report with a separate approver is issued by
   the approver only after it (dbo.IssueReportRevision, 52048) */
IF COL_LENGTH('dbo.CalibrationReportRevision', 'FirstSignedByUserId') IS NULL
    ALTER TABLE dbo.CalibrationReportRevision ADD FirstSignedByUserId INT NULL;
GO
IF COL_LENGTH('dbo.CalibrationReportRevision', 'FirstSignedDate') IS NULL
    ALTER TABLE dbo.CalibrationReportRevision ADD FirstSignedDate DATETIME2(3) NULL;
GO

/* A level is taken by an Open or Issued revision; a Cancelled one gives it back
   (dbo.DecideReportUpdateRequest counts Issued only), so deciding again after a rejection works.
   The first version covered every status - replaced when found. */
IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE object_id = OBJECT_ID('dbo.CalibrationReportRevision')
             AND name = N'UX_CalibrationReportRevision_Item_Level' AND has_filter = 0)
    DROP INDEX UX_CalibrationReportRevision_Item_Level ON dbo.CalibrationReportRevision;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID('dbo.CalibrationReportRevision')
                 AND name = N'UX_CalibrationReportRevision_Item_Level')
    CREATE UNIQUE NONCLUSTERED INDEX UX_CalibrationReportRevision_Item_Level
        ON dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId, UpdateLevel)
        WHERE Status <> N'Cancelled';
GO

/* One correction at a time per report - the report row's key, (OrderDetailId, OrderDetailsItemId).
   The first version keyed on the item id alone - replaced when found. */
IF EXISTS (SELECT 1 FROM sys.index_columns AS ic
           INNER JOIN sys.indexes AS i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
           WHERE i.object_id = OBJECT_ID('dbo.CalibrationReportRevision')
             AND i.name = N'UX_CalibrationReportRevision_OneOpen'
           GROUP BY i.index_id HAVING COUNT(*) = 1)
    DROP INDEX UX_CalibrationReportRevision_OneOpen ON dbo.CalibrationReportRevision;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE object_id = OBJECT_ID('dbo.CalibrationReportRevision')
                 AND name = N'UX_CalibrationReportRevision_OneOpen')
    CREATE UNIQUE NONCLUSTERED INDEX UX_CalibrationReportRevision_OneOpen
        ON dbo.CalibrationReportRevision (OrderDetailId, OrderDetailsItemId)
        WHERE Status = N'Open';
GO
