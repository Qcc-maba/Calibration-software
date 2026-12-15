/*
    dbo.CustomerPortalRequestEvent                                                      MBA-1030
    ---------------------------------------------------------------------------------------------
    The history of a portal request: every status change and decision, who made it and when.

    dbo.CustomerPortalRequest keeps only the latest state - ResolvedByUserId and ResolutionNotes are
    overwritten by the next change - so "who decided this was the lab's fault, and when" was lost
    as soon as the request moved on. MBA-1030 requires the decision to be "saved in the request
    history"; this table is that history, for every request type.

    Written by:
        dbo.DecideReportUpdateRequest     EventType 'Decided'        (New -> InProgress)
        dbo.ResolveCustomerPortalRequest  EventType 'StatusChanged'  (any change it makes)

    The submission itself is not repeated here: it is the request row's CreatedDate and
    SubmittedByEmail. Readers (dbo.GetPortalRequestHistory) show it as the first entry.

    UserId is dbo.Users.ID for MBA staff; a customer cancelling their own request has no user row,
    so ActorEmail records who it was. Append-only: nothing updates or deletes a row.
*/
IF OBJECT_ID('dbo.CustomerPortalRequestEvent', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CustomerPortalRequestEvent
    (
        CustomerPortalRequestEventId BIGINT IDENTITY(1,1) NOT NULL,
        CustomerPortalRequestId      BIGINT        NOT NULL,

        EventType    NVARCHAR(20)   NOT NULL,
        FromStatus   NVARCHAR(20)   NULL,
        ToStatus     NVARCHAR(20)   NULL,
        UpdateCause  NVARCHAR(20)   NULL,     /* 'Lab' | 'Customer', on a ReportUpdate decision */
        Notes        NVARCHAR(1000) NULL,

        UserId       INT            NULL,     /* dbo.Users.ID; NULL when a customer acted */
        ActorEmail   NVARCHAR(100)  NOT NULL,
        CreatedDate  DATETIME2(3)   NOT NULL
            CONSTRAINT DF_CustomerPortalRequestEvent_CreatedDate DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT PK_CustomerPortalRequestEvent PRIMARY KEY CLUSTERED (CustomerPortalRequestEventId),
        CONSTRAINT FK_CustomerPortalRequestEvent_Request FOREIGN KEY (CustomerPortalRequestId)
            REFERENCES dbo.CustomerPortalRequest (CustomerPortalRequestId),
        CONSTRAINT CK_CustomerPortalRequestEvent_Type CHECK (EventType IN (N'Decided', N'StatusChanged')),
        CONSTRAINT CK_CustomerPortalRequestEvent_Cause CHECK (UpdateCause IN (N'Lab', N'Customer'))
    );

    CREATE NONCLUSTERED INDEX IX_CustomerPortalRequestEvent_Request
        ON dbo.CustomerPortalRequestEvent (CustomerPortalRequestId, CreatedDate);
END
GO
