/*
    dbo.PriorityStatusOutbox / dbo.PriorityStatusWriteMode: sending states              MBA-911
    ---------------------------------------------------------------------------------------------
    Phase 3 of MBA-911: the outbox's accepted events can now be written into Priority's load table
    by dbo.SendPriorityStatusOutbox. This file widens the two tables for it. Replayable: every step
    checks first.

    dbo.PriorityStatusWriteMode.Mode gains 'Send'. Until someone sets it, nothing changes: the row
    stays 'ReportOnly' and the sender does nothing.

    dbo.PriorityStatusOutbox.State gains the sending life cycle:

        Pending   accepted while the mode was 'Send', waiting for the sender.
        Sent      written into priority_kyul.dbo.MBA_CALIBLOAD_INIT; Priority has not answered yet.
        Loaded    Priority's loader accepted it (amaba.dbo.MBA_CALIBLOAD.LSTATCODE 20).
        Rejected  Priority's loader refused it (LSTATCODE 30). Never resent automatically: a
                  rejection means Priority refused the content, so a resend fails again. A person
                  decides.

    'ReportOnly' rows stay as they are, and are never sent: the dry-run log stays a dry-run log.

    New columns, all NULL for rows that were never sent:
        SentAt             when the sender wrote it into Priority's load table (UTC)
        SendAttempts       how many times the sender tried
        SendError          the last error, while it is still Pending
        PriorityInitKline  MBA_CALIBLOAD_INIT.KLINE, the row it became on the Priority server
        PriorityLoadId     priority_kyul.dbo.MBA_CALIBLOAD.CALIBLOAD = amaba.dbo.MBA_CALIBLOAD.EXTKEY
        AnsweredAt         when Priority's answer (Loaded / Rejected) was seen here (UTC)
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

/* ---- the switch -------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.check_constraints
           WHERE name = 'CK_PriorityStatusWriteMode_Mode'
             AND parent_object_id = OBJECT_ID('dbo.PriorityStatusWriteMode')
             AND definition NOT LIKE '%Send%')
    ALTER TABLE dbo.PriorityStatusWriteMode DROP CONSTRAINT CK_PriorityStatusWriteMode_Mode;
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints
               WHERE name = 'CK_PriorityStatusWriteMode_Mode'
                 AND parent_object_id = OBJECT_ID('dbo.PriorityStatusWriteMode'))
    ALTER TABLE dbo.PriorityStatusWriteMode WITH CHECK
        ADD CONSTRAINT CK_PriorityStatusWriteMode_Mode CHECK (Mode IN ('Off', 'ReportOnly', 'Send'));
GO

/* ---- the outbox's states ------------------------------------------------------------------ */
IF EXISTS (SELECT 1 FROM sys.check_constraints
           WHERE name = 'CK_PriorityStatusOutbox_State'
             AND parent_object_id = OBJECT_ID('dbo.PriorityStatusOutbox')
             AND definition NOT LIKE '%Pending%')
    ALTER TABLE dbo.PriorityStatusOutbox DROP CONSTRAINT CK_PriorityStatusOutbox_State;
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints
               WHERE name = 'CK_PriorityStatusOutbox_State'
                 AND parent_object_id = OBJECT_ID('dbo.PriorityStatusOutbox'))
    ALTER TABLE dbo.PriorityStatusOutbox WITH CHECK
        ADD CONSTRAINT CK_PriorityStatusOutbox_State
            CHECK (State IN ('ReportOnly', 'Refused', 'Pending', 'Sent', 'Loaded', 'Rejected'));
GO

/* ---- the sending columns ------------------------------------------------------------------ */
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'SentAt') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD SentAt DATETIME2(3) NULL;
GO
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'SendAttempts') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD SendAttempts INT NOT NULL
        CONSTRAINT DF_PriorityStatusOutbox_SendAttempts DEFAULT (0);
GO
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'SendError') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD SendError NVARCHAR(400) NULL;
GO
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'PriorityInitKline') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD PriorityInitKline INT NULL;
GO
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'PriorityLoadId') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD PriorityLoadId INT NULL;
GO
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'AnsweredAt') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD AnsweredAt DATETIME2(3) NULL;
GO

/* The calibration conclusion sent to Priority as MBA_STATUSNAME: a Priority customer number that
   Priority uses as a conclusion code (99 meets the specification, 37 does not, 39 cannot be
   determined). Taken from the device's status when GR / UG is recorded, and carried on to the H1 /
   H2 after it, as the workstations do. NULL = none known; sent as ''. See
   dbo.RecordPriorityStatusEvent. Values 38, 40 and 45 wait for MBA-1074. */
IF COL_LENGTH('dbo.PriorityStatusOutbox', 'Conclusion') IS NULL
    ALTER TABLE dbo.PriorityStatusOutbox ADD Conclusion VARCHAR(16) NULL;
GO

/* The sender's two queues: what to send, and what is waiting for Priority's answer. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = 'IX_PriorityStatusOutbox_Sending'
                 AND object_id = OBJECT_ID('dbo.PriorityStatusOutbox'))
    CREATE NONCLUSTERED INDEX IX_PriorityStatusOutbox_Sending
        ON dbo.PriorityStatusOutbox (State, OutboxId)
        INCLUDE (Doc, StatusCode)
        WHERE State IN ('Pending', 'Sent');
GO
