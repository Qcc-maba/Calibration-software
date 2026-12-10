/*
    dbo.Users.CanApproveReports                                                            MBA-1005
    ---------------------------------------------------------------------------------------------
    The second-signature authorization: a user who may approve (second-sign) a calibration report.

    Why a column of its own: nothing held this before. The CalibratorCertificationAuthorities are
    calibration fields (CO2, baths, chambers, ...) that say what a calibrator may calibrate, not who
    may approve a report, and STAGE had 0 rows assigned there (06/12). Agreed on the ticket (38651):
    a per-user flag with a checkbox in user management.

    How the report screen uses it (MBA-1005, criterion 13):
      - Calibrator 1 holds it and the customer has no second-signature instruction
        (Customers.SignatureAmount <> 2): Calibrator 1 is the approver.
      - Otherwise Calibrator 1 picks the approver from the users who hold it, never themselves
        when the customer requires a second person.

    NOT NULL DEFAULT 0, so nobody gains the right by the column landing; an admin grants it per user
    through dbo.EditUserRecord. Replayable.
*/
IF COL_LENGTH('dbo.Users', 'CanApproveReports') IS NULL
    ALTER TABLE dbo.Users ADD CanApproveReports BIT NOT NULL
        CONSTRAINT DF_Users_CanApproveReports DEFAULT (0);
GO
