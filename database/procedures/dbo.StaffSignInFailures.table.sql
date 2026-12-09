/*
    dbo.StaffSignInFailures                                                               MBA-1082
    ---------------------------------------------------------------------------------------------
    One row per staff sign-in attempt on the internal app's public host (cal.qcc.co.il / Vercel)
    that was not followed by a success. dbo.ReserveStaffSignInAttempt counts the rows and adds one
    in the same locked step, before the password is checked; dbo.RecordStaffSignInResult deletes
    the e-mail's rows after a success. So every row is a failure, or an attempt still in flight.

    Why it exists: users.signIn had no limit at all, and staff passwords are compared in plaintext
    (SEC-4); in the local copy of PROD data 2,133 of 2,146 users shared one 4-character password.
    Vercel runs several instances at once and recycles them, so a counter in the app's memory
    would let a guesser through by spreading requests; the count has to live in the database.

    The station app does NOT use this table. A station counts its own failures in memory, so an
    attack on cal.qcc.co.il cannot lock a calibrator out of their own station.

    Email is stored trimmed and lower-cased. ClientIp is the first x-forwarded-for hop Vercel
    sets (an IPv6 address cut to its /64, which one client normally controls whole), or NULL when
    there is none. A successful sign-in deletes that e-mail's rows; rows older
    than a day are pruned by dbo.RecordStaffSignInResult. Nothing else reads it.

    Read it with:
        SELECT TOP (50) * FROM dbo.StaffSignInFailures ORDER BY FailureId DESC;
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF OBJECT_ID('dbo.StaffSignInFailures', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.StaffSignInFailures
    (
        FailureId  BIGINT IDENTITY(1,1) NOT NULL,
        Email      NVARCHAR(100) NOT NULL,
        ClientIp   VARCHAR(45)   NULL,
        FailedAt   DATETIME2(3)  NOT NULL
            CONSTRAINT DF_StaffSignInFailures_FailedAt DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_StaffSignInFailures PRIMARY KEY CLUSTERED (FailureId)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffSignInFailures_Email_FailedAt'
                 AND object_id = OBJECT_ID('dbo.StaffSignInFailures'))
    CREATE INDEX IX_StaffSignInFailures_Email_FailedAt ON dbo.StaffSignInFailures (Email, FailedAt);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_StaffSignInFailures_ClientIp_FailedAt'
                 AND object_id = OBJECT_ID('dbo.StaffSignInFailures'))
    /* Not filtered on purpose: a filtered index makes every INSERT fail (Msg 1934) in a session
       with QUOTED_IDENTIFIER OFF, which is sqlcmd's default and the setting a procedure keeps if
       it was created from such a session. */
    CREATE INDEX IX_StaffSignInFailures_ClientIp_FailedAt ON dbo.StaffSignInFailures (ClientIp, FailedAt);
GO
