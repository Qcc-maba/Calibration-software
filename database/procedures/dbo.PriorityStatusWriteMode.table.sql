/*
    dbo.PriorityStatusWriteMode                                                        MBA-911
    ---------------------------------------------------------------------------------------------
    The switch for reporting the Calibrator app's calibration steps to Priority. One row.

        Off        : dbo.RecordPriorityStatusEvent records nothing (the kill switch).
        ReportOnly : events are checked and recorded in dbo.PriorityStatusOutbox, and are NEVER sent.
                     This is the dry run the ticket asks for: a week of it can be compared with what
                     Priority actually recorded before anything is written to the ERP.

        Send       : accepted events wait for dbo.SendPriorityStatusOutbox, which writes them into
                     Priority's load table (phase 3). Added by
                     database/schema/dbo.PriorityStatusOutbox.Sending.sql, which widens the CHECK
                     constraint below; this file still creates the phase 2 table it changes.

    Changing the mode is a deliberate, logged act: set UpdatedBy and Reason.
        UPDATE dbo.PriorityStatusWriteMode
        SET Mode = 'Off', UpdatedAt = SYSUTCDATETIME(), UpdatedBy = N'<who>', Reason = N'<why>'
        WHERE Id = 1;
*/
/*
    QUOTED_IDENTIFIER / ANSI_NULLS must be ON: set explicitly so the object does not depend on the client that deploys it (sqlcmd defaults
    QUOTED_IDENTIFIER to OFF). Same convention as dbo.CalibrationReportFile.table.sql.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.PriorityStatusWriteMode', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.PriorityStatusWriteMode
    (
        Id         TINYINT        NOT NULL
            CONSTRAINT DF_PriorityStatusWriteMode_Id DEFAULT (1),
        Mode       VARCHAR(12)    NOT NULL,
        UpdatedAt  DATETIME2(3)   NOT NULL
            CONSTRAINT DF_PriorityStatusWriteMode_UpdatedAt DEFAULT (SYSUTCDATETIME()),
        UpdatedBy  NVARCHAR(100)  NULL,
        Reason     NVARCHAR(400)  NULL,
        CONSTRAINT PK_PriorityStatusWriteMode PRIMARY KEY CLUSTERED (Id),
        CONSTRAINT CK_PriorityStatusWriteMode_SingleRow CHECK (Id = 1),
        CONSTRAINT CK_PriorityStatusWriteMode_Mode CHECK (Mode IN ('Off', 'ReportOnly'))
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM dbo.PriorityStatusWriteMode)
    INSERT INTO dbo.PriorityStatusWriteMode (Id, Mode, UpdatedBy, Reason)
    VALUES (1, 'ReportOnly', N'MBA-911', N'Initial state: record and check, never send.');
GO
